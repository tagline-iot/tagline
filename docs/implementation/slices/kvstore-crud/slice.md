# Implementation slice: kvstore-crud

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

Implement binary-safe get, put, delete, and exists operations for the standalone kvstore, with explicit allocator ownership and missing-key semantics.

## Requirement IDs

ADR-002 §4,§6,S03

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §4 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the core is a synchronous SQLite library and the schema stores binary keys and values. The supplied ADR label has no literal §4 heading; this explicit binary-safe core/schema decision is the operative source. | `kvstore/src/root.zig` public `Store` API and package-owned key/value schema; `kvstore/README.md` for the ownership contract. Keep raw SQLite handles private and do not touch the root application database. | Package tests using keys and values containing zero bytes, non-UTF-8 bytes, and empty values; reopen the file and read them back unchanged. Assert overwrites replace the complete value and never use text length/termination semantics. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes, including binary round-trip and overwrite tests. |
| ADR-002 §6 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the core provides CRUD and transactional persistence, with explicit ownership/capability boundaries. The supplied ADR label has no literal §6 heading; the S03 queue entry and the synchronous-core decision define this slice's subset. | `kvstore/src/root.zig` prepared-statement CRUD methods. `get` accepts the caller's allocator and returns an allocated copy; the caller frees it with that allocator. `put` copies input synchronously; delete/exists do not borrow data after return. | Tests use `std.testing.allocator` to free every successful `get`, verify missing `get` is `null`, missing `delete` is a no-op/false result, missing `exists` is false, and close/reopen preserves committed values. Include an allocation-failure or cleanup-focused test where practical without exposing SQLite resources. | Focused package tests pass repeatedly and no allocator leak is reported by the test allocator; source review confirms every statement is finalized and every owned read buffer has one documented owner. |
| S03 | [Implementation queue](../../SLICES.md) defines this slice as binary-safe `get`, `put`, `delete`, `exists`, and explicit allocator ownership after the completed lifecycle slice. The current [kvstore lifecycle implementation](../kvstore-sqlite-lifecycle/slice.md) is the predecessor API and test/build boundary. | `kvstore/src/root.zig`, package test coverage compiled by `kvstore/build.zig`, and `kvstore/README.md` if public CRUD names/ownership need documenting. Add only package-local schema/API code; no root `src/`, adapters, or protocol policy. | End-to-end temporary-file test: open, put binary entries, exists/get, overwrite, delete, missing-key behavior, close/reopen, and cleanup. Keep tests independent and assert exact byte slices/lengths. | Isolated package build/test passes; a source inspection finds no QuickJS, libuv, or root-application imports and no raw SQLite handle in the public API. |

## Scope

### Included

- A package-owned initial key/value schema suitable for this slice: binary
  key/value columns with a key uniqueness constraint and `WITHOUT ROWID`,
  while leaving version, TTL, scan, and CAS columns/semantics to later slices.
- Synchronous `Store` methods for `put`, `get`, `delete`, and `exists`, using
  prepared statements and SQLite BLOB bindings/reads so embedded NULs,
  arbitrary bytes, and empty byte slices round-trip exactly.
- An explicit read ownership contract: `get` returns either `null` for a
  missing key or a newly allocated value owned by the allocator passed to
  `get`; callers must free successful results with that same allocator.
  Inputs to `put` are borrowed only for the call and are copied by SQLite;
  no returned slice aliases SQLite memory.
- Deterministic missing-key behavior: `get` returns `null`, `exists` returns
  `false`, and `delete` is a successful no-op with a `false`/not-removed
  result. `put` inserts or replaces the complete value for an existing key.
- Focused package tests and minimal README/API documentation for the public
  methods, binary behavior, ownership, and missing-key contract.

### Excluded

- Batches, explicit transactions spanning multiple public operations, CAS,
  versions, atomic increments, TTL/expiry, scans/cursors, quotas, tenants,
  async workers, QuickJS, libuv, and protocol-specific semantics; these are
  later slices in `docs/implementation/SLICES.md`.
- Changes to the root application's `src/lib/db`, application migrations,
  HTTP/UDP handlers, or any non-`kvstore/` consumer. The package's lifecycle
  implementation is reused through its public `Store` boundary only.
- Exposing SQLite handles/statements, returning SQLite-owned column memory, or
  accepting text-only keys/values. Crash recovery, contention benchmarks, and
  cross-process guarantees remain outside S03.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all`; repeat it; use focused filters for CRUD/missing-key tests; inspect `kvstore/` for absence of QuickJS/libuv/root-application imports and public raw SQLite handles. | Passed in coding and testing sessions: package tests passed twice with 9/9 tests; an additional public CRUD filter command exited 0; source-isolation inspection found no forbidden imports or public raw SQLite handles. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed in testing session: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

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

- A fresh store must create the key/value table before the first CRUD call;
  reopening an existing file must preserve entries and not recreate or erase
  them. A schema/create failure must use the existing stable SQLite error
  mapping and close the store through the lifecycle cleanup path.
- Bind and step failures must finalize their prepared statement immediately;
  `get` must free its partially allocated output on any later failure. A
  missing row must not allocate a caller-visible value or report an error.
- A zero-length key and value are valid byte slices unless SQLite/package
  invariants prove otherwise; embedded NUL and non-UTF-8 bytes must be tested
  as BLOBs. Values returned by `get` must remain valid after statement
  finalization and must be freed exactly once by the caller.
- `put` must replace an existing key atomically at the single statement
  boundary; delete of an absent key must not remove another row or fail.
  Operations after `Store.close` must retain the predecessor's `error.Sqlite`
  behavior.
- Tests must defer store close and allocator frees immediately, remove their
  temporary database files, and run repeatedly with the debug/test allocator
  so leaks or double frees are observable.

## Remaining limitations

- ADR-002 is narrative and has no literal numbered §4 or §6 headings. This
  plan maps §4 to its explicit binary-safe schema/core statements and §6 to
  the CRUD/ownership boundary named by S03 and the ADR's core decision; it
  does not infer later async, capability, or protocol semantics.
- ADR-002 does not specify the exact public Zig signatures, initial table
  name, whether `delete` reports a removal count, or whether empty keys are
  legal. Coding must choose a small stable API, document it, and test it. The
  recommended contract in this plan is `get` -> nullable allocated bytes,
  `put` -> success/error, `delete` -> removed boolean, and `exists` -> bool;
  if empty keys are rejected, record the stable error and rationale.
- The current compiler is Zig 0.16.0 while ADR-002 targets Zig 0.17. Coding
  and testing must record the compiler actually used; no Zig 0.17 validation
  may be claimed unless that compiler is available.
- The schema intentionally omits version/expiration/update metadata needed by
  later slices. S03 proves normal close/reopen persistence only, not crash
  recovery, WAL recovery, contention behavior, or performance.

## Slice sizing

This is one reviewable slice. The schema, four synchronous operations, BLOB
binding/copy semantics, and missing-key behavior form one public storage
boundary and are covered by a compact package test matrix. Batches, CAS,
versioning, scans, and adapters are explicitly sequenced into later slices;
splitting individual CRUD methods would leave no coherent ownership contract.
