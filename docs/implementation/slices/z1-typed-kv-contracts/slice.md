# Implementation slice: z1-typed-kv-contracts

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Owner architectural decision (2026-11-12)](#owner-architectural-decision-2026-11-12)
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

Establish typed, versioned, tenant-aware KV envelopes, codecs, revisions/CAS,
migrations, and indexed repository primitives over the standalone `kvstore`
boundary, including the transaction and outbox capabilities required by the
application adapter.

## Owner architectural decision (2026-11-12)

The intended durable owner for documented records is the standalone `kvstore`
package, not application-owned SQL in
`src/app/repository/impl/kv_repository.zig`. It is acceptable and required to
extend `kvstore` with the missing support. The implementation path is:

- extend `kvstore.Store`/`kvstore.Transaction` with the typed-record, revision,
  tenant/key, index, and outbox-relay primitives needed by the application;
- keep application policy and codecs in an adapter/repository that calls the
  public `kvstore` API;
- use the same `kvstore.Transaction` for record/index changes and outbox
  enqueue;
- do not add or extend application `kv_entries`/`kv_indexes` SQL as the target
  design; and
- define how the application composition root opens, owns, migrates, and
  closes the `kvstore` database.

The existing `kvstore` outbox enqueue API is useful but incomplete for the
application relay. The package extension must either provide or deliberately
scope claim, lease recovery, retry, acknowledgement, dead-letter, and
retention operations, with tests for their ownership and transaction behavior.
This decision supersedes the application-`Db` boundary assumption elsewhere
in this plan.

## Requirement IDs

ADR-0004 KV practices 1-9,ADR-0004 invariants 3/4,ADR-0002,FIX-DURABLE,FIX-TENANTS

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0004 KV practices 1–3; ADR-0004 stored value/version format; ADR-0002 | `pigeon-lns-zig-rewrite/ADR-001-zig.md` §SQLite key/value persistence practices 1–3 and §Stored value and version format; `docs/adr/0002-sqlite-kvstore.md` decision; Z0 `DURABLE-001/002` and `TENANTS-001` rows | `src/app/repository/impl/kv_repository.zig`; new codec/envelope support beside the repository; `src/app/migrations.zig`; `src/lib/db.zig`; `src/lib/db/sqlite/storage.zig` | Codec round trips and rejects malformed JSON, unknown `kv_format`, unsupported schema, missing/mismatched identity, invalid tenant, and invalid key; fresh/upgrade/reopen migration tests | A typed record round trip stores and reloads namespaced key, kind, format, schema version, tenant, payload, revision, and timestamp; incompatible rows return typed errors and are never treated as missing or overwritten |
| ADR-0004 KV practices 2, 4; ADR-0004 invariant 3; FIX-TENANTS | ADR-001 practices 2/4, stored envelope identity agreement, and invariant 3; Z0 `TENANTS-001/002` plus the explicit tenant lookup/update gaps in `PARITY_LEDGER.md` | `src/app/repository/impl/kv_repository.zig`; `src/app/repository/impl/tenants_repository.zig` for tenant validation conventions; `src/app/migrations.zig` for KV indexes/constraints; `src/app/repository/repository.zig` only if a typed repository interface is needed | Canonical key constructor/normalization; two tenants with colliding logical identifiers remain isolated; tenant mismatch is rejected; duplicate indexed identity is rejected; stale-index detection/repair or fail-closed behavior is tested | Indexed lookup and mutation always include tenant identity, uniqueness is enforced by SQLite, and a record/index update is atomic on one `Db` transaction |
| ADR-0004 KV practices 5–6; ADR-0004 invariants 3/4; FIX-DURABLE | ADR-001 practices 5/6, revision/CAS rules, and invariants 3/4; Z0 `DURABLE-001/002` and duplicate/injected-failure gaps | `src/app/repository/impl/kv_repository.zig`; `src/app/repository/transaction.zig`; existing transaction tests/callers | Insert-only missing-key semantics; expected-revision update/delete; revision conflict; exactly one increment per successful mutation; transaction rollback and reopen; duplicate logical mutation does not silently overwrite or create an unbounded effect | CAS returns conflict for stale revisions, preserves revision across reopen/migration, and multi-statement record/index mutations roll back together |
| ADR-0004 KV practices 7–9; ADR-0004 invariants 3/4; ADR-0002 | ADR-001 practices 7–9 and invariants 3/4; ADR-0002 SQLite durability/boundedness decision; current `Db` ownership and statement conventions in `AGENTS.md` | `src/app/repository/impl/kv_repository.zig`; `src/app/migrations.zig`; `src/lib/db/sqlite/storage.zig`; `src/test_root.zig`; Makefile | Payload/key logging is absent; bounded decoded payload/read and index operations; busy/locked, disk/full, allocation, statement, migration, and commit-failure cleanup; durable committed state is visible after reopen | Focused host tests show no partial state after injected failure, committed data survives close/reopen, resource ownership is released on every error path, and reads respect configured bounds |

## Scope

### Included

- Extend the standalone `kvstore` package and replace the application SQL KV
  repository with a typed application-facing envelope and codec contract:
  canonical namespaced keys, tenant identity, `kind`, `kv_format`,
  `schema_version`, `revision`, payload, and `updated_at_ms`.
- Add explicit typed errors and fail-closed decode/validation, including envelope/payload/key/tenant agreement and supported-version checks; use JSON UTF-8 payloads with documented binary encoding where required by the codec.
- Add/extend `kvstore` migrations, preserving compatible existing data only
  through an explicit legacy migration path, and add the package-owned indexes
  and constraints needed for named indexed lookup primitives and uniqueness.
- Add insert/get/update/delete primitives with expected-revision CAS, bounded
  reads, allocator-safe ownership, and transaction variants over the public
  `kvstore` API; expose no SQLite C types or ad hoc SQL to application callers.
- Add focused tests for codecs, migrations, tenant isolation, indexed lookup/duplicate/stale-index behavior, CAS, rollback, commit fault, reopen, malformed/unsupported data, and resource/error cleanup.

### Excluded

- Actor lifecycle/admission/restart shell work (the sibling `z1-runtime-actor-shell` slice).
- Outbox claim/lease/retry/dead-letter/relay behavior and business state-plus-outbox composition (the sibling `z1-transactional-outbox` slice); this slice may preserve or test only the KV transaction boundary it needs.
- Tenant/device/session/domain repositories, protocol semantics, idempotency policy beyond the KV primitive, QuickJS/async adapters, Semtech/LoRaWAN/management traffic, encryption-at-rest, replication, and production backup qualification.
- Historical audit/event revisions: `revision` remains the per-key optimistic-concurrency counter, not an append-only history.
- Keeping the application-owned `kv_entries`/`kv_indexes` schema as a second
  durable source of truth.
- New architecture/reference documentation: the ADRs and Z0 ledger remain the normative sources; update them only if a later owner-approved decision changes the contract.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | N/A — no `ui/` changes |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='kv|migration|transaction'` and repeat after any correction; final `make tagline-host-ci` | PASS — focused gate and final CI returned 0; independent full run reported 141/141 tests passed, including the commit-fault ownership regression |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | PASS — `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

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

- Fresh database, existing raw-KV upgrade, idempotent migration rerun, migration/DDL failure rollback, reopen after commit, and reopen after failed commit.
- Empty/oversized/malformed JSON, invalid UTF-8 or binary representation, missing/unknown envelope fields, unknown `kv_format`, unsupported/newer `schema_version`, failed migration, key-kind-tenant mismatch, invalid tenant/key components, and allocator failure while decoding.
- Insert duplicate, missing get/delete, stale expected revision, successful update/delete revision increments, delete/reinsert semantics, duplicate indexed identity, stale or missing index, and cross-tenant colliding identifiers.
- Busy/locked and full-storage errors, statement-finalization and transaction cleanup, bounded payload/read/index limits, sensitive-data non-logging, and no leaked allocated record/index buffers.
- Transaction with record plus index mutation commits together or rolls back together; injected failure leaves neither partial record nor partial index; committed state is authoritative after close/reopen.

## Remaining limitations

- The current schema has only raw binary key/value rows at migration 4; coding must choose a deterministic legacy-import policy (or explicitly reject legacy rows) and record the choice in tests. No silent reinterpretation is acceptable.
- The ADR requires a JSON initial format and typed codecs but does not name the first concrete domain record. Use a small test fixture record/codec to prove the contract without starting Z3 tenant/device/session repositories; record-kind registry documentation is not part of this slice unless needed by the implementation.
- The exact canonical escaping/normalization rule, maximum key/payload sizes, and index-repair policy are implementation choices constrained by the ADR. They must be explicit in the API/tests and cannot weaken tenant scoping or fail-closed behavior.
- SQLite busy/full behavior and allocation-failure injection may be difficult to reproduce on every host; if an environment cannot induce them, retain deterministic adapter/fault-hook coverage and report the unverified OS condition rather than claiming it passed.
- No UI tests apply: this slice changes Zig storage and application repositories only. The final CI command still covers formatting, build, and all host tests.
