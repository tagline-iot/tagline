# Implementation slice: outbox-fault-tests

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

Add crash and fault-injection tests covering before/after commit, before publish, after transport acknowledgement, and before delivered-state update, proving committed events survive and duplicates remain idempotency-safe.

## Requirement IDs

ADR-003 Fault tests,slice 8

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Fault tests, slice 8 | [ADR-003 Decision](../../../adr/0003-transactional-outbox.md#decision) requires at-least-once delivery with stable `event_id`, lease/fencing protection, no network I/O inside a SQLite write transaction, and idempotent consumers; the [implementation queue](../../SLICES.md) assigns crash-point, restart, duplicate-delivery, stale-worker, and idempotency evidence to this slice. | `kvstore/src/root.zig` and `kvstore/src/root_test.zig` own same-connection commit/rollback and the existing commit-fault hook; `src/app/outbox/relay.zig` owns claim/publish/conditional-delivery ordering; `src/app/repository/impl/outbox_repository.zig` owns durable transitions and `event_id` + `lease_token` fencing; `src/app/outbox/transport.zig`, `src/app/outbox/relay_test.zig`, and `src/app/repository/impl/outbox_repository_test.zig` own the relay fault/publisher and durable/reopen assertions. | Add deterministic tests for before/after commit, before publish, after transport acknowledgement/before delivered-state update, stale-worker updates, restart recovery, stable identity/payload, and safe duplicate publication using an idempotency-aware recording publisher. | `cd kvstore && zig build test`, `make tagline-host-test TAGLINE_TEST_FILTER='outbox fault|outbox crash|outbox restart|outbox duplicate|outbox stale|outbox idempot'`, repeated focused runs, `make tagline-host-ci`, and the docs check pass. |

## Scope

### Included

- Add a deterministic test-controlled interruption seam at the transaction and
  relay boundaries needed to model before-commit, after-commit, before-publish,
  after-transport-acknowledgement, and before-delivered-state-update stops.
  Simulate a crash by stopping/closing and reopening the same temporary
  database; do not use an uncontrolled process kill.
- Add focused SQLite/relay tests asserting transaction outcomes, lease
  recovery, stable `event_id`, unchanged binary payload, stale-token
  rejection, duplicate publication, and final delivered state across restart.
- Add an idempotency-aware recording transport double that records publication
  history by `event_id`, accepts repeated events safely, and exposes enough
  evidence to distinguish a permitted at-least-once duplicate from loss or
  mutation.
- Keep hooks test-only or inert by default; preserve claim -> publish outside
  transaction -> conditional update and existing ownership boundaries.

### Excluded

- Exactly-once delivery or relay-side duplicate suppression; at-least-once
  duplicate publication is expected and idempotency is the consumer contract.
- New schema/migrations, transport protocols, retry/backoff, retention,
  replay, queue limits, metrics, QuickJS, routes, or load benchmarks.
- Real broker/service crash orchestration, filesystem fault injection, OS
  signals, multi-process kills, and nondeterministic timing races.
- Changes to `kvstore/` transaction semantics unless an existing public API is
  insufficient for the required commit/restart evidence. The existing public
  commit fault hook should be reused before adding a new one.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox fault|outbox crash|outbox restart|outbox duplicate|outbox stale|outbox idempot'` |  |
| Standalone transaction behavior | always | `cd kvstore && zig build test` |  |
| Full host verification | always | `make tagline-host-ci` |  |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` |  |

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

- Before commit: injected stop leaves neither business mutation nor outbox
  event visible after reopen; the database remains usable and the same ID can
  be committed later.
- After commit: the event and exact binary payload survive close/reopen and
  migration rerun, with no duplicate outbox row.
- Before publish: an interrupted processing lease is recovered and republished
  with the same ID and a fresh fencing token; the stale token cannot update it.
- After transport acknowledgement / before delivered update: restart causes
  one safe duplicate with the same ID and payload, then only the current lease
  marks the row delivered.
- Stale worker acknowledgements, retries, and dead-letter updates cannot
  overwrite a newer lease or terminal state.
- Repeated stop, restart, recovery, acknowledgement, and duplicate delivery
  release statements, transactions, buffers, worker threads, and temp/WAL
  files on success and injected-error paths.

## Remaining limitations

- ADR-003 defines outcomes but not a fault-hook API or crash mechanism. Coding
  must choose the smallest deterministic seam, keep it disabled by default,
  and state whether it is test-only; a real process kill is not required.
- Close/reopen tests prove the durable state machine, not an OS power loss or
  external broker transaction. Protocol acknowledgement remains covered by
  the transport-adapter tests.
- No new guide, reference, or ADR is planned; ADR-003 and this plan are the
  sources of truth unless coding exposes a reusable fault API.
- The UI gate does not apply because no `ui/` paths are in scope.

## Slice sizing

This is one reviewable boundary: every case exercises the same durable event,
lease fencing, restart recovery, and duplicate/idempotency invariant. The
expected change is limited to relay/repository test seams and focused tests,
roughly a few hundred lines. No split is proposed.
