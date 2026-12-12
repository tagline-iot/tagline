# Implementation slice: kvstore-explicit-operation-names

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

</details>
<!-- docs-nav:end -->

## Objective

Make raw KV operation names explicit by adding putRaw/getRaw/deleteRaw and insertRaw with clear upsert versus create-only semantics, while preserving structured record APIs.

## Requirement IDs

User request: explicit raw KV operation naming and create-only versus upsert semantics

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Owning module and paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| RAW-OPS-001 — Raw operation names are explicit: expose `putRaw`, `getRaw`, `deleteRaw`, and `insertRaw` for opaque binary key/value rows, including the transaction equivalents where the same raw mutation boundary exists. Remove ambiguous raw call-site usage of `put/get/delete`; do not rename unrelated collection/map helpers. | User request: “explicit raw KV operation naming”; current `kvstore` public API and callers; ADR-001 §“SQLite key/value persistence practices” (typed repositories must sit above the storage implementation) | Standalone core API in `kvstore/src/root.zig`; public/core tests in `kvstore/src/root_test.zig` and embedded lifecycle tests in `kvstore/src/root.zig`; raw operation callers in `kvstore/src/async.zig`, `kvstore/src/benchmark.zig`, and `kvstore/src/recovery_test.zig`; package reference in `kvstore/README.md` | Compile-time/public API coverage plus raw CRUD, transaction, async worker, benchmark/recovery call-site updates; verify structured `Record` APIs still compile and are not renamed | `cd kvstore && zig build test` exits 0, with all raw tests using the explicit names and no remaining ambiguous raw `Store`/`Transaction` calls in the package |
| RAW-OPS-002 — `putRaw` is upsert/replace: it creates a missing key and fully replaces an existing value, while preserving binary-safe copying, expiry/version behavior, and existing transaction lifecycle/error semantics. | User request: “clear upsert versus create-only semantics”; existing `Store.put`/`putWithExpiry` implementation and ADR-001 §“Stored value and version format” (missing records are insert-only for typed writes; revision semantics remain distinct) | `Store.putInTransaction` and public raw write wrappers in `kvstore/src/root.zig`; transaction raw wrapper; README API reference | Create then replace with binary/empty values, version increment on replacement, borrowed-input copying, transaction commit/rollback, post-close behavior, and `putRaw` compatibility with existing expiry/version paths | Focused KV tests show a missing key is created, an existing key is replaced rather than rejected, and the resulting value/version are correct after reopen |
| RAW-OPS-003 — `insertRaw` is create-only: it inserts a missing key and rejects an existing key without overwriting its value or version; `getRaw` returns an owned copy or `null`; `deleteRaw` removes a key and reports whether anything was removed. | User request: “insertRaw with clear … create-only semantics”; existing SQLite primary-key constraint/error mapping and raw CRUD behavior in `kvstore` | Raw public/transaction API and constraint mapping in `kvstore/src/root.zig`; package tests in `kvstore/src/root_test.zig`; README reference | Missing-key insert, duplicate insert error with unchanged prior value/version, missing/existing get, delete true/false, binary and empty key/value ownership, and transaction duplicate rollback/reuse | `cd kvstore && zig build test` demonstrates duplicate `insertRaw` is surfaced as the package’s existing stable constraint error and never silently upserts |
| RAW-OPS-004 — Structured record APIs remain distinct and unchanged: record insert remains create-only, record reads/updates/deletes retain their typed envelope, tenant, revision, and error behavior, and application repository callers continue to use those APIs rather than raw operations. | User request: “while preserving structured record APIs”; ADR-001 §“SQLite key/value persistence practices” and “Stored value and version format”; current typed application repository in `src/app/repository/impl/kv_repository.zig` | Structured API in `kvstore/src/root.zig`; typed repository boundary in `src/app/repository/impl/kv_repository.zig` and `src/app/repository/transaction.zig`; existing repository transaction tests | Existing typed KV/transaction tests compile and pass, including duplicate record insert, typed get/update/delete, tenant/revision checks, rollback/reopen; assert naming changes do not route structured writes through raw upsert behavior | `make tagline-host-test TAGLINE_TEST_FILTER='kv|migration|transaction'` exits 0; final `make tagline-host-ci` exits 0 |

## Scope

### Included

- Add explicit raw names at the synchronous `kvstore` Store and transaction
  boundaries, update package-internal raw callers, and document the distinction
  between upsert (`putRaw`) and create-only (`insertRaw`).
- Add focused duplicate/replace/missing/delete/ownership/version tests and keep
  existing binary, expiry, transaction, async, recovery, and close behavior
  covered through the renamed calls.
- Update the existing `kvstore/README.md` reference text and examples for the
  public raw API. No new ADR is needed: the request clarifies names for
  behavior already present and is consistent with ADR-001's typed repository
  boundary.

### Excluded

- Any change to the structured `RecordInput`/`Record` APIs, typed repository
  validation, tenant namespacing, index behavior, or revision/CAS policy.
- New raw semantics such as expiry-aware `insertRaw`, a new error type, or a
  second storage schema; preserve existing lower-level behavior unless a test
  exposes a naming-only regression.
- QuickJS/async public API redesign. The async worker's internal dispatch must
  call the explicit core raw methods, but this slice does not add a separate
  async insert operation unless required to compile an existing raw caller.
- UI work and protocol/domain repository behavior.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build test` | pass — exit 0 (testing pass 2) |
| Host regression | changes affect application KV integration | `make tagline-host-test TAGLINE_TEST_FILTER='kv|migration|transaction'` | pass — exit 0 (testing pass 2) |
| Full verification | before completion | `make tagline-host-ci` | pass — exit 0 (testing pass 2) |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass — `errors: 0`, `issues: []` (testing pass 2) |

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

- Duplicate `insertRaw` must return the existing stable constraint error, leave
  the prior bytes and version untouched, and consume/roll back an active
  transaction according to the current transaction contract.
- `putRaw` replacement must advance the raw row version exactly once; a failed
  write or commit must not leave a partial replacement, and committed bytes
  must be visible after close/reopen.
- Missing `getRaw` and `deleteRaw` are ordinary absence results (`null` and
  `false`); existing rows return owned copies and `true`, including empty and
  embedded-zero keys/values.
- Borrowed key/value buffers may be mutated after a successful synchronous or
  transaction call without changing persisted bytes; all owned reads and
  statements must still be released on allocation, SQLite, duplicate, and
  transaction-finalization errors.
- Calls after `Store.close()` and mutations after transaction commit/rollback
  retain the current stable errors; async worker post/failure and recovery
  tests must continue to exercise the renamed raw core calls.

## Remaining limitations

- The request does not require retaining deprecated raw aliases. The coding
  role should remove or avoid public `put/get/delete` aliases for raw `Store`
  and `Transaction` methods unless an existing external package target proves
  they are needed; if compatibility aliases are retained, they must be clearly
  deprecated and tests must ensure structured names cannot be confused with
  them.
- Existing `insertRecord` is already create-only and should remain the named
  structured operation; do not reinterpret `insertRaw` as a record-envelope
  operation or expose SQLite handles/SQL to application code.
- No OS-level busy/full or allocator-fault condition is required specifically
  by this naming slice; preserve existing deterministic/error-path coverage and
  report any environment-dependent checks that cannot be reproduced.
