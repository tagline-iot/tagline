# Implementation slice: outbox-transaction-api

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

Add same-connection transaction APIs for KV mutation plus outbox enqueue, explicit commit/rollback ownership, payload copying, and failure-injection tests.

## Requirement IDs

ADR-003 Public boundary,slice 2

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Public boundary | [ADR-003 Public boundary](../../../adr/0003-transactional-outbox.md#public-boundary) requires KV writes and `enqueue` to share one transaction object, with explicit commit/rollback ownership and owned or copied payload buffers; arbitrary asynchronous awaits and external atomicity are out of scope. | `kvstore/src/root.zig` is the standalone synchronous KV/public SQLite boundary. Its existing `Store` write helpers, `BatchOperation` API, private SQLite state, and commit fault hook are the implementation seams. `kvstore/README.md` is the public ownership/API reference. The application `src/app/migrations.zig` outbox is not the same connection and must not be used by this API. | Add package tests for one transaction containing put/delete plus enqueue, commit visibility after reopen, explicit rollback, commit/rollback ownership and repeated-finalization behavior, copied payload/metadata buffers, enqueue constraint failure rollback, and injected commit failure. Preserve existing CRUD, atomic, expiry, and recovery tests. | The focused package suite proves that a committed KV mutation and outbox row appear together on reopen, any rollback/failure leaves neither, and mutating caller buffers after `enqueue` cannot change the committed event. The public API exposes no SQLite handle and documents who must finalize the transaction. |
| slice 2 | [Implementation queue](../../SLICES.md) narrows this slice to same-connection KV-plus-outbox transactions, ownership, copying, and failure-injection tests after the outbox schema slice. Existing `Store`/SQLite tests and the completed atomic-ops/recovery slices define compatibility expectations for errors, versions, rollback, and cleanup. | Keep production changes inside `kvstore/src/root.zig`; update `kvstore/README.md` with signatures, lifecycle, event-field ownership, and the synchronous/no-await contract. Add only package-local tests/build wiring if the current test layout requires it. | Exercise fresh and reopened stores, successful commit, explicit rollback, operation failure, outbox duplicate/constraint failure, commit fault hook, caller-buffer mutation before commit, transaction finalization on every path, and operations after finalization. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-outbox --summary all` passes twice, formatting and boundary inspection pass, and the docs check reports zero errors/issues. |

## Scope

### Included

- Add a synchronous, package-owned transaction handle that starts on the
  existing `Store` SQLite connection and offers the KV mutations needed by
  this slice plus `enqueue` before an explicit `commit` or `rollback`.
- Define one terminal ownership rule for the transaction: the caller owns
  finalization, successful commit or explicit rollback consumes the handle,
  and all error paths release statements and copied event buffers without
  committing partial work. Repeated finalization and use-after-finalization
  must return a stable error rather than touch SQLite.
- Make enqueue inputs (event identity/metadata and binary payload) owned by the
  transaction or copied into SQLite safely before the borrowed caller memory
  can change. Preserve binary and empty payloads and stable event identity;
  do not add relay claim, retry, or delivery behavior.
- Add deterministic fault injection at the transaction commit boundary and
  tests that inspect both KV and outbox state before/after rollback, injected
  failure, reopen, and caller-buffer mutation. Preserve the existing
  `Store.put`, `delete`, `applyBatch`, and recovery semantics.
- Document the public synchronous API and its ownership/lifecycle contract in
  `kvstore/README.md`; keep SQLite types and handles private.

### Excluded

- Relay claims, lease recovery, publishing, retries, dead-lettering, delivery
  acknowledgements, wakeups, transport adapters, metrics, quotas, and
  QuickJS/async transaction bindings; those are later ADR-003 slices.
- Holding a transaction across asynchronous or JavaScript awaits, nested
  transactions/savepoints, cross-database or external-service atomicity, and
  a generic SQL/SQLite-handle escape hatch.
- Changes to `src/app` handlers, repositories, the application migration
  boundary, the `src/lib/db` abstraction, or the unrelated UI and protocol
  layers. The app outbox schema remains a separate migration artifact unless
  coding demonstrates a minimal compatibility adjustment is required.
- A second public transaction implementation in the root application. The
  standalone `kvstore` connection is the only owner of this API in this slice.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-outbox --summary all` and repeat it; run `zig version`; inspect the public API for SQLite handles and run `zig fmt --check src/root.zig` from `kvstore/`. | Pass: Zig 0.16.0; both package runs completed 47/47; `zig fmt --check kvstore/src/root.zig kvstore/src/root_test.zig` passed; public API inspection found no SQLite handle exposure. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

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

- A successful transaction commits the KV mutation and exactly one outbox
  event together on the same connection; reopening the file observes both.
- Explicit rollback, a failed KV operation, an outbox identity/constraint
  failure, or an injected commit failure leaves neither side visible, both
  before and after reopening. Existing committed rows remain unchanged.
- Enqueue accepts binary, empty, and mutable caller buffers, copies every
  borrowed field needed after the call, and frees those copies on commit,
  rollback, operation error, and allocation failure. Tests mutate all source
  buffers before commit and compare exact bytes after reopen.
- Commit and rollback are caller-owned terminal operations. Test commit then
  rollback, rollback then commit, repeated terminal calls, and mutation after
  finalization for stable errors and no double-free or open transaction.
- Every prepared statement and transaction-owned allocation is released on
  success, failure, and test assertion paths; `Store.close` is called only
  after the transaction is finalized. A reopened store remains usable after
  each injected failure.
- The API must not retain a SQLite transaction while an arbitrary asynchronous
  callback runs; tests remain synchronous and bounded.

## Remaining limitations

- ADR-003 names the public boundary but does not prescribe concrete Zig type
  names, event metadata types, whether enqueue returns an event identifier,
  or whether transaction methods include every existing mutation. Coding must
  choose the smallest consistent API, document it, and test the choices.
- The predecessor migration slice created an outbox table in
  `src/app/migrations.zig`, while the same-connection KV API belongs to the
  independent `kvstore` SQLite package. The coding role must verify the actual
  `kvstore` schema at startup and add only the minimal package-local schema
  compatibility needed for an outbox row; it must not falsely claim atomicity
  across the two databases. If this requires moving or duplicating migration
  ownership, stop and report the exact conflict for owner direction.
- SQLite's bind behavior and allocator failures must not be used as an
  implicit ownership contract. The implementation should make copied-buffer
  lifetime explicit and use the existing deterministic commit fault hook (or
  a narrowly scoped extension) rather than timing-dependent filesystem faults.
- The UI gate does not apply. Zig 0.17 compatibility remains unverified if
  the available compiler is 0.16, and later relay/QuickJS fault semantics are
  outside this slice.

## Slice sizing

This is one reviewable slice. The transaction handle, enqueue copy/ownership
rule, same-connection SQL, and failure tests are one coupled public boundary;
splitting them would leave atomicity untested. Relay and QuickJS integration
remain independent later slices. No split is proposed.
