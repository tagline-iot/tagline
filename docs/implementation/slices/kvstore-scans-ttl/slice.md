# Implementation slice: kvstore-scans-ttl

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

Implement bounded binary-prefix scans with cursor pagination, expiry filtering, and bounded TTL cleanup batches for the kvstore.

## Requirement IDs

ADR-002 §8,S05

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| ADR-002 §8 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the schema stores binary keys/values, expirations, and update timestamps in a `WITHOUT ROWID` table; expired data is filtered at read time and removed in bounded batches. ADR-002 has no literal §8 heading, so this decision text is the operative source. | `kvstore/src/root.zig` owns the private SQLite schema and synchronous API. Extend the existing `kvstore_entries` schema without losing CRUD/S04 rows; add expiry metadata and any update timestamp needed for deterministic ordering/cleanup. Keep SQLite handles private. `kvstore/README.md` documents the public scan, cursor, expiry, and cleanup ownership/limit contract. | Package tests for binary-prefix ordering and boundaries, empty/non-UTF-8 prefixes, cursor continuation, limit bounds, expired-vs-live reads, expiry persistence/reopen, and cleanup batches. Preserve existing CRUD/atomic tests. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes repeatedly; focused assertions prove scans never return expired rows, cursors make progress without duplicates, and each cleanup call deletes at most the requested batch. |
| S05 | [Implementation queue](../../SLICES.md) defines this bounded slice as binary-prefix scans, cursors, expiry filtering, and cleanup after S04. The existing standalone package and its public API/tests are the implementation boundary. | Add the smallest synchronous API that returns owned key/value records in SQLite BLOB key order, accepts a binary prefix and opaque/binary-safe continuation cursor, enforces a positive caller limit (with a package safety cap if needed), and exposes bounded expired-row deletion. Do not add async workers, tenant policy, QuickJS, libuv, or protocol semantics. | End-to-end temporary-file tests use keys with embedded zero/non-UTF-8 bytes, pages at multiple limits, a cursor from one page to the next, rows at/just beyond prefix boundaries, past/future/no expiry, cleanup limits smaller than the expired population, reopen persistence, and close/error cleanup. | Isolated package tests pass with no allocator leaks; source review confirms prepared statements are finalized, returned buffers/cursors have explicit ownership, expired records are invisible to reads/scans, and cleanup is transactionally bounded. |

## Scope

### Included

- A schema-compatible expiry representation for `kvstore_entries`, including
  migration of databases produced by S03/S04 without changing existing
  versions or values. Expiry must distinguish no expiry from an absolute
  expiration and use one documented time unit; the implementation should make
  the observation time explicit or otherwise testable rather than baking wall
  clock timing into assertions.
- Synchronous package-owned scan types and methods in `kvstore/src/root.zig`:
  binary prefix matching, lexicographic BLOB ordering, a caller limit, and a
  continuation cursor that can be passed back to obtain the next page. Results
  and any cursor bytes are caller-owned and must not alias SQLite storage or
  temporary statement memory.
- Read-time expiry filtering for all read paths whose existing contract says a
  key is present (`get`, `exists`, `version`, and scans). A missing/expired key
  must not be resurrected or counted as a live scan result; mutation/version
  behavior for an expired row must be documented and tested.
- An expiry-aware write/update API that preserves the existing binary ownership
  contract, plus a bounded cleanup operation that deletes no more than the
  requested number of expired rows in one transaction and reports a useful
  count. Cleanup ordering must be deterministic enough for cursor/batch tests.
- Focused package tests and the public `kvstore/README.md` contract for API
  signatures, time units, cursor semantics, ordering, allocation ownership,
  limit validation, and cleanup behavior. Keep the tests deterministic and
  bounded.

### Excluded

- Async worker/host-loop completion, QuickJS collections, capability or tenant
  enforcement, quotas, protocol-specific TTL policy, LoRaWAN/MQTT integration,
  replication, crash recovery, and performance benchmarking; these belong to
  S06 onward or ADR-002 open validation.
- A user-held transaction or snapshot API, arbitrary SQL, raw SQLite handles,
  server-side background expiry thread, unbounded vacuum/compaction, or a scan
  over values without a key prefix. The core only provides synchronous,
  caller-bounded primitives.
- Changes to the root application's `src/` database layer or any HTTP/MQTT/
  LoRaWAN handler. The standalone `kvstore/` package remains independent of
  libuv, QuickJS, and application policy.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `zig version`; `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all`; repeat the package command; inspect `kvstore/` for forbidden host/runtime imports and public SQLite handles; run `git diff --check`. Use the repeated full suite as focused evidence because predecessor validation recorded Zig 0.16.0, whose test runner rejected `--test-filter`. | pass — Zig 0.16.0; package suite passed twice with 16/16 tests each; forbidden dependency search produced no matches; SQLite handles remain private implementation details; `git diff --check` passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass — `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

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

- A fresh database and a database created by the S03/S04 schema must both gain
  expiry metadata without losing binary rows, counters, versions, or committed
  values. Reopen must preserve expiry state and scan ordering.
- Empty prefixes, empty keys, embedded zero bytes, non-UTF-8 bytes, prefixes
  that are exact keys, and prefixes with no matches must have deterministic
  results. Prefix matching must not accidentally use NUL-terminated text or
  include a lexicographically adjacent key outside the prefix.
- A page with zero/negative/over-capacity limit, a cursor from the wrong prefix,
  a cursor at the final key, and a malformed cursor must have a documented
  stable result/error and must not allocate or leak a partial page. A valid
  cursor must make strict progress and never repeat a row, including when rows
  are inserted or expired between calls within the documented consistency
  boundary.
- Rows with no expiry, expiry in the future, expiry exactly at the observation
  time, and expiry in the past must be covered. Expired rows must be hidden by
  reads/scans and must not make a cursor skip or duplicate live rows. Expiry
  and update timestamps must use a range-safe integer representation.
- Cleanup with zero, one, and a limit below/above the number of expired rows
  must delete at most the requested number, leave live/future rows untouched,
  return the actual count, and be safe to rerun. A failure during cleanup must
  roll back rather than partially commit beyond the transaction's bounded
  batch; statements and transactions must be finalized/closed on every path.
- Returned records and cursors must remain valid after SQLite statements are
  finalized and must be freed with the documented allocator. Closed stores,
  failed migrations, allocation failures where practical, and temporary test
  databases must follow the existing lifecycle/error and cleanup conventions.

## Remaining limitations

- ADR-002 does not define exact public names, cursor encoding, default/max page
  size, time source, or whether expired writes replace an expired physical row
  in place. Coding must choose the smallest binary-safe contract, document it
  in `kvstore/README.md`, and test it deterministically. Recommended shape:
  absolute `expires_at_ms` plus an explicit observation time for scan/cleanup,
  a cursor containing the last returned key, lexicographic `key > cursor`
  continuation within the same prefix, and a bounded cleanup limit.
- The ADR mentions update timestamps but does not state whether they are public
  or only an internal cleanup/order aid. Keep them private unless the chosen
  scan result needs them; if an API-visible timestamp is introduced, document
  its units and mutation semantics rather than exposing SQLite representation.
- The existing package was previously validated with Zig 0.16.0 while the ADR
  targets Zig 0.17.0. Record the compiler actually used and do not claim
  Zig-0.17 compatibility without that compiler.
- SQLite snapshot consistency across separate scan calls is not promised by
  the synchronous API. If the implementation cannot hold a read transaction,
  document that concurrent mutation/cleanup between pages may change the set;
  the cursor still must make strict key-order progress.

## Slice sizing

This remains one reviewable slice. Schema expiry metadata, read filtering,
prefix scans, cursor continuation, and bounded cleanup all depend on the same
key-ordering and row-liveness rules and can be covered in one package module
plus its README/tests. Splitting scan pagination from TTL would duplicate the
schema and make the required expired-row/cursor interaction harder to review.
