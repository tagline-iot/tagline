# Implementation slice: z1-transactional-outbox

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

Establish bounded same-connection transactional outbox behavior for the Pigeon-ready application shell, including durable event identity, claim and lease fencing, retry/dead-letter transitions, retention and restart recovery without network I/O in write transactions.

## Requirement IDs

ADR-0004 §Z1,ADR-0003,LUA-OUTBOX,FIX-DURABLE,FIX-TENANTS

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0004 §Z1; ADR-0003 state-plus-event atomicity and public boundary | [ADR-0004 §Decision, §Z1](../../../pigeon-lns-zig-rewrite/ADR-001-zig.md#decision); [ADR-0003 §Decision, §Public boundary](../../../adr/0003-transactional-outbox.md#decision) | `src/app/repository/transaction.zig`, `src/app/repository/impl/kv_repository.zig`, `src/app/repository/impl/outbox_repository.zig`, `src/lib/db.zig`, `src/app/migrations.zig` | Commit and rollback tests combine a typed KV mutation and copied binary outbox payload on one connection; injected commit failure leaves neither row; reopen preserves both state and event identity | A focused host test proves one committed transaction contains both the business record and exactly one stable event, while rollback/fault paths contain neither and perform no external publish |
| ADR-0003 relay flow; LUA-OUTBOX | [ADR-0003 §Storage model](../../../adr/0003-transactional-outbox.md#storage-model); [Lua SPEC §9.2](../../../pigeon-lns-lua/SPEC.md#92-session-transaction); [Lua `outbox_repository`](../../../pigeon-lns-lua/apps/repository/outbox_repository.lua) and connector worker | `src/app/repository/impl/outbox_repository.zig`, `src/app/outbox/relay.zig`, `src/app/outbox/transport.zig`, `src/app/outbox/mock.zig`, `src/app/outbox/relay_test.zig`, `src/app/outbox/outbox_test.zig` | Ready rows are claimed in deterministic bounded batches; lease token and expiry are persisted; transport runs after claim commit; matching token alone can acknowledge; expired leases can be reclaimed with a new token | Focused relay tests prove bounded claims, no network/transport callback while the SQLite write transaction is open, and conditional delivery acknowledgement with `event_id` plus current `lease_token` |
| ADR-0003 retries/dead-letter/retention; LUA-OUTBOX | [ADR-0003 §Storage model](../../../adr/0003-transactional-outbox.md#storage-model); [Lua SPEC §5.6](../../../pigeon-lns-lua/SPEC.md#56-pigeonintegration), [§12.3](../../../pigeon-lns-lua/SPEC.md#123-durable-outbox), and [§12.4](../../../pigeon-lns-lua/SPEC.md#124-dead-letters) | `src/app/repository/impl/outbox_repository.zig`, `src/app/outbox/relay.zig`, `src/app/outbox/relay_test.zig`, `src/app/repository/impl/outbox_repository_test.zig` | Retryable failures preserve identity/payload, increment attempts and schedule bounded backoff; permanent/exhausted failures become dead; delivered retention is bounded and dead replay is explicit | Focused tests prove retry/dead transitions are lease-fenced, backoff is bounded/overflow-safe, retention affects only old delivered rows, replay preserves identity/payload, and dead rows are not claimed before replay |
| ADR-0004 invariants 3/4; FIX-TENANTS | [ADR-0004 invariants 3–4](../../../pigeon-lns-zig-rewrite/ADR-001-zig.md#invariants); [Lua SPEC §16.3](../../../pigeon-lns-lua/SPEC.md#163-tenant-isolation); Lua outbox schema `migrations/001_initial.sql` (`outbox_events.tenant_id`) | `src/app/migrations.zig`, `src/app/repository/transaction.zig`, `src/app/repository/impl/outbox_repository.zig`, `src/app/outbox/relay.zig` and their tests | Every enqueue/claim/relay event carries a required tenant ID; equal aggregate/event identifiers from different tenants remain distinct and cannot cross-read or cross-update; stale tenant/token attempts are rejected | A two-tenant fixture commits colliding aggregate IDs with distinct durable events, claims them with tenant identity intact, and proves tenant mismatch cannot acknowledge, retry, replay, or alter the other row |
| FIX-DURABLE | [ADR-0004 §Decision, KV practices 4–9](../../../pigeon-lns-zig-rewrite/ADR-001-zig.md#decision); Lua SPEC §§9.2 and 12.3; existing SQLite migration/restart behavior | `src/app/migrations.zig`, `src/app.zig`, `src/app/repository/transaction_test.zig`, `src/app/repository/impl/outbox_repository_test.zig`, `src/app/outbox/relay_test.zig` | Fresh migration and reopen retain schema, payload bytes, stable event ID, attempts, delivered/dead state, and processing lease; recovery makes expired processing rows claimable without reviving terminal rows | Restart tests close/reopen the database at pending, processing, delivered, retry, and dead states, then verify exact durable transitions and unchanged event identity/payload |

## Scope

### Included

- Complete the application-owned outbox contract on the existing SQLite
  migration/transaction/repository/relay foundation, including a required
  `tenant_id` on durable events and all copied claim records.
- Preserve the same-connection transaction boundary for typed KV mutation plus
  outbox enqueue, with explicit ownership/copying, stable event identity and
  binary payload bytes.
- Verify and, where needed, finish bounded claim batches, lease expiry
  recovery, unique fencing tokens, conditional acknowledgement, retry and
  dead-letter transitions, bounded backoff, delivered retention, dead replay,
  queue limits, and restart recovery.
- Add focused host tests for two-tenant isolation, commit/rollback/fault paths,
  stale-token fencing, resource cleanup, persistence across reopen, and the
  guarantee that transport/network work occurs only after a write transaction
  has committed.
- Update the existing outbox reference/API documentation only if the final
  tenant-scoped public shape is not accurately represented by source and the
  ADRs; no new decision record is expected.

### Excluded

- Semtech UDP, LoRaWAN protocol/crypto, device/session repositories, actor
  ownership, management HTTP, and production Pigeon traffic.
- New transport protocols or network clients; transports remain adapters called
  after the durable claim transaction.
- QuickJS bindings, cross-database/external-service atomicity, exactly-once
  delivery, per-aggregate ordering, and multi-node coordination.
- Deployment qualification, physical power-loss testing, and final Lua/Zig
  cutover. Those are later Z5–Z8 responsibilities; this slice only provides
  deterministic host restart/recovery evidence.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox|transaction.*outbox|restart.*outbox|tenant.*outbox'` | Pass (independently observed in testing pass 5; exit 0). Atomicity, tenant, claim/lease, retry/dead, retention/replay, transport-ordering, and restart tests pass. |
| Full host verification | always | `make tagline-host-ci` | Pass (independently observed in testing pass 5; exit 0). Formatting, host build, and complete host test suite pass. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass (independently observed in testing pass 5): `errors: 0`, `issues: []`, `ok: true`; no new docs page is required unless the public API shape changes. |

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

- A failed enqueue, typed-state write, statement prepare/step, or commit rolls
  back the complete same-connection transaction; the database and transaction
  object remain safely reusable according to their ownership contract.
- Duplicate event identity is rejected or idempotently handled according to
  the chosen API, without creating a second logical event or changing the
  original payload; retries and replay never replace `event_id`, tenant, or
  payload bytes.
- Claim limits, queue limits, lease durations, retry attempts, retention and
  replay limits reject invalid/overflowing values before unbounded allocation
  or a write transaction; empty queues are safe.
- The relay claims a bounded batch, commits, then invokes transport. A
  transport failure cannot acknowledge an event; a stale worker cannot update a
  newer lease, delivered row, dead row, or another tenant's row.
- Lease expiry recovery is inclusive at the boundary, clears only the current
  processing lease, and gives the next claim a different fencing token.
- Restart/reopen preserves pending, processing, retry, delivered and dead
  durable state; expired processing rows recover, while delivered/dead rows do
  not become pending implicitly.
- Every returned event/batch, payload, token, statement, transaction and
  partial allocation has an explicit cleanup path on success and failure.
- Tenant identity is required at the enqueue and relay boundary; no event or
  claim API may silently default a missing tenant or perform an unscoped update.

## Remaining limitations

- `LUA-OUTBOX`, `FIX-DURABLE`, and `FIX-TENANTS` are requirement labels rather
  than standalone files. The Lua implementation and schema are the behavior
  reference; this Zig slice must record any intentional differences in its
  handoff rather than claim full Lua parity from host tests alone.
- The existing Zig schema uses a compact event model and currently lacks the
  Lua fields such as application/integration/correlation IDs. This slice must
  add only fields needed by the stated contract (especially required
  `tenant_id`) or explicitly defer the rest; it must not expand into a full
  Pigeon domain schema.
- ADR-0003 leaves exact token encoding, retry constants, jitter distribution,
  retention cutoff convention, queue limits, and clock source open. Coding
  must choose bounded, injectable values, test boundary behavior, and state
  those choices in its handoff.
- SQLite serializes writes and host restart tests cannot prove power-loss
  durability or target radio deadlines. No network broker, external service,
  or cross-database atomicity claim is made.
- No UI gate applies because this repository has no `ui/` paths in scope.

## Slice sizing

This is one reviewable persistence/relay boundary: the transaction API,
tenant-bearing outbox schema, repository state machine, relay ordering, and
their tests share the event identity and lease-fencing invariants. Splitting
tenant schema, claims, and retries would leave the required atomic/recovery
contract untestable as a whole. Protocol, transport-client, QuickJS, and
deployment work remains excluded.
