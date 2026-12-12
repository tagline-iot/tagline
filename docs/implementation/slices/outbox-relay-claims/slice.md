# Implementation slice: outbox-relay-claims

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

Implement bounded outbox ready-batch claims, unique lease/fencing tokens, conditional delivery acknowledgements, and expired-lease recovery.

## Requirement IDs

ADR-003 Relay flow,slice 3

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Relay flow, slice 3 — bounded ready-batch claims | [ADR-003 Relay flow](../../../adr/0003-transactional-outbox.md#storage-model) requires a short `BEGIN IMMEDIATE` claim transaction, a small bounded ready batch, and no network I/O while the transaction is open; [SLICES.md](../../SLICES.md) assigns claims to this slice. | Own the policy in a new `src/app/repository/impl/outbox_repository.zig`, using `src/lib/db.zig` and the existing migration-owned `outbox` table. Register focused unit coverage through `src/test_root.zig`; do not place relay policy in `src/lib`. | Fixture rows ordered by `available_at_ms`, `created_at_ms`, and `event_id`; zero/oversized limits and invalid timestamps/durations; two database handles claiming concurrently without overlapping rows; returned metadata and binary payload ownership. | Repeated focused Zig tests show each successful claim returns at most the configured bounded batch, only ready pending rows are claimed, rows become processing with a lease, and concurrent workers receive disjoint claims. |
| ADR-003 Relay flow, slice 3 — unique lease/fencing tokens | [ADR-003 Relay flow](../../../adr/0003-transactional-outbox.md#storage-model) requires short leases and unique fencing tokens; the schema fields are defined by the completed schema migration in `src/app/migrations.zig`. | Generate one fresh token per claimed event in the application repository, persist it with `lease_expires_at_ms`, and expose it with the claimed event. If the generic statement boundary needs binary access, extend `src/lib/db/sqlite/storage.zig`/`src/lib/db.zig` with a borrowed blob reader; the repository must copy returned data before finalizing the statement. | Claim the same event in separate lease generations after recovery and assert tokens differ; assert token is returned and persisted, and that each returned event owns independent copied metadata/payload buffers. | A test proves a stale token cannot authorize a later lease generation, while the current token can acknowledge exactly its own claim. |
| ADR-003 Relay flow, slice 3 — conditional delivery acknowledgements | [ADR-003 Relay flow](../../../adr/0003-transactional-outbox.md#storage-model) requires delivery to be marked conditionally with both `event_id` and `lease_token`, after publishing outside SQLite. This slice covers the persistence transition only; transport adapters are slice 4. | Add an application repository method that updates `outbox` only when the event is `processing` and the supplied token matches, setting `delivered`/`delivered_at_ms` and clearing lease fields. Keep the method transactional and report whether one row matched. | Acknowledge with the current token, repeat it, use a wrong token, use an unknown event, and use a stale token after recovery; inspect state, delivery timestamp, lease fields, and row-count behavior. | Focused tests show only the matching active lease transitions to delivered; stale, wrong, duplicate, and unknown acknowledgements leave the row unchanged. |
| ADR-003 Relay flow, slice 3 — expired-lease recovery | [ADR-003 Relay flow](../../../adr/0003-transactional-outbox.md#storage-model) requires recovering expired leases before claiming ready work; retries/backoff/dead-letter behavior is explicitly deferred to slice 6. | Add an application repository recovery operation that, in a short write transaction, changes `processing` rows with `lease_expires_at_ms <= now` back to `pending`, clears token/expiry/delivery fields as appropriate, and leaves unexpired or terminal rows unchanged. | Rows expired before, exactly at, and after the supplied time; delivered/dead/pending rows; a recovered event can be reclaimed with a new token and a stale acknowledgement fails. | Focused tests show recovery count/state changes are exact and a later bounded claim can reclaim expired work without reviving delivered or dead rows. |

## Scope

### Included

- Add the application-owned outbox repository and a small public claim/lease
  model: validate bounded limits and time values, recover expired processing
  rows, claim ready rows in deterministic order with a short transaction, and
  return copied event metadata/payload plus each fencing token and expiry.
- Add conditional delivered acknowledgement keyed by both event identity and
  lease token, with row-count-based success and no transition for stale or
  duplicate acknowledgements.
- Add the minimal reusable database statement support required to read a BLOB
  as a borrowed row slice, keeping SQLite C details inside `src/lib/db` and
  copying bytes into application-owned claim records.
- Add focused repository/database tests and import the test module from
  `src/test_root.zig`. Preserve the existing migration schema and use
  `beginTransaction()`/`Transaction.db()` for grouped writes.

### Excluded

- MQTT, HTTP, UDP, ZeroMQ, libuv wakeups, transport adapters, and any network
  I/O. Publishing must remain a caller concern after the claim transaction
  commits; transport semantics belong to `outbox-transport-adapters`.
- Retry backoff/jitter, retry failure transitions, dead-letter replay,
  retention, metrics, backpressure, ordering, and relay scheduling; these are
  later ADR-003 slices.
- Outbox enqueue/transaction ownership changes, schema/migration changes, and
  QuickJS bindings. The completed schema and predecessor API remain inputs.
- HTTP endpoints or service registration. Claims are an internal repository
  boundary, not a CRUD resource.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox claim\|outbox lease\|outbox delivery\|outbox recovery'`, then `make tagline-host-ci` | Passed in testing pass 3: both commands exited 0. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed in testing pass 3: exit 0, `errors: 0`, `issues: []`, `ok: true`. |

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

- Invalid batch limit, lease duration, and timestamp inputs fail before any
  write transaction; a zero-row ready queue commits cleanly and returns an
  empty owned batch.
- A failure preparing, stepping, updating, or committing a claim/recovery/
  acknowledgement transaction rolls back and releases the transaction lock;
  later operations on the same database remain usable.
- Two SQLite handles against one file cannot claim the same pending event;
  claims are bounded and deterministic within each committed transaction.
- A claim result owns all returned strings, token bytes, and payload bytes;
  statement cleanup, partial-result cleanup, transaction rollback, and batch
  deallocation must be covered on success and allocation/error paths.
- Recovery at the lease boundary is inclusive (`expiry <= now`); stale
  acknowledgements after recovery are rejected, while an unexpired lease and
  terminal rows remain untouched.
- Reopening the database preserves a processing lease and its token; after a
  later recovery, a new claim receives a different token and the old token
  cannot acknowledge it.

## Remaining limitations

- ADR-003 does not prescribe public Zig names, token encoding, maximum batch
  size, lease duration defaults, or timestamp source. Coding must choose and
  document a small explicit bound and validation policy, use the existing
  millisecond time helper only at the caller/composition boundary or accept
  injected `now_ms` for deterministic tests, and report the choices in its
  handoff. The repository should not hide wall-clock reads in tests.
- The migrated schema does not enforce a UNIQUE constraint on `lease_token`.
  The implementation must make every successful claim generation fresh and
  test fencing by event/token predicates; adding a schema migration is outside
  this slice unless the existing schema makes the requirement impossible.
- The current DB statement abstraction has no blob accessor. Extending it is
  acceptable only as a minimal generic resource-layer API; SQLite C types must
  remain private and no application module may import `storage.zig`.
- Network publish success/failure and retry semantics are not observable here;
  this slice only establishes the durable claim and acknowledgement boundary.
- No new guide, reference page, or ADR is required: ADR-003 owns the relay
  contract and the implementation queue owns slice sequencing. Update a
  reference only if coding introduces a reusable public API contract that is
  not adequately documented in source.

## Slice sizing

This is one reviewable persistence boundary: one application repository, a
minimal generic BLOB-read accessor if required, and focused transition tests.
Claims, recovery, and conditional acknowledgement are inseparable because
they share the lease-token fencing invariant. Transport/retry/scheduling work
is already split into later slices, so no further split is proposed.
