# Implementation slice: outbox-retries-operations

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

Implement outbox retry scheduling with exponential backoff and jitter, dead-letter transitions, retention and replay tooling, and delivery metrics with focused tests.

## Requirement IDs

ADR-003 Retries and operations,slice 6

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Relay flow, slice 6 — retry scheduling and operations | [ADR-003 Storage model](../../../adr/0003-transactional-outbox.md#storage-model) requires bounded exponential backoff with jitter, fenced retry/dead transitions, delivered retention, dead-letter replay, metrics, and explicit operational backpressure; [SLICES.md](../../SLICES.md) assigns these policies to slice 6. | `src/app/repository/impl/outbox_repository.zig` owns SQL transitions, replay, retention, and queue-depth/backpressure queries; `src/app/outbox/relay.zig` owns retry policy, jitter/configuration, permanent-failure handling, and delivery counters; `src/app/outbox/relay_test.zig` and `src/app/repository/impl/outbox_repository_test.zig` own focused behavior tests; `src/test_root.zig` registers any new test module. Existing `src/app/outbox/transport.zig` remains the publish-result boundary. | Repository tests cover fenced retry/dead updates, stale-token rejection, replay selection, delivered-row retention, and queue limits. Relay tests cover deterministic backoff/jitter bounds, retryable versus permanent outcomes, max-attempt dead-lettering, metrics, and backpressure without losing leases or falsely acknowledging events. | `make tagline-host-test TAGLINE_TEST_FILTER='outbox retry|outbox dead|outbox retention|outbox replay|outbox metric|outbox backpressure'` passes; tests show `available_at_ms` is delayed according to configured policy, dead rows are not claimed until replay, retained rows are removed only past the configured cutoff, and counters/limits reflect the observed transitions. |

## Scope

### Included

- Extend the repository with conditional, `event_id` + `lease_token` fenced
  transitions for retryable failures and permanent/max-attempt dead-lettering,
  preserving `last_error`, attempts, and stable event identity.
- Add configurable bounded exponential retry delay with a deterministic clock
  and injectable jitter source for tests. Define overflow-safe behavior and
  explicit bounds for base delay, maximum delay, jitter, and maximum attempts.
- Add operational repository methods for deleting delivered rows older than a
  cutoff, listing/selecting dead rows for replay, and replaying them back to
  pending with cleared lease/error metadata. Replay must be explicit and
  bounded; it must not alter event identity or payload.
- Add bounded queue/backpressure policy at the relay/repository boundary. The
  limit must be checked atomically with the relevant admission/transition and
  return a stable error or metric rather than silently dropping an event.
- Add delivery metrics for attempts, acknowledgements, retryable failures,
  permanent failures/dead letters, stale fenced updates, and queue-limit
  rejections, with a read-only snapshot suitable for focused tests.
- Add focused local SQLite tests and deterministic relay tests; keep all
  blocking SQLite and transport work on the existing relay worker thread.

### Excluded

- Changes to the transactional enqueue API, QuickJS authorization/quotas,
  transport wire protocols, libuv handle ownership, HTTP routes/UI, or
  external broker/admin tooling.
- Per-aggregate ordering, exactly-once delivery, cross-process metrics
  aggregation, and a new metrics backend. Metrics are in-process operational
  counters for this slice.
- A new schema migration unless the existing `last_error`, state, attempts,
  timestamps, and lease columns cannot represent the required transitions;
  any unavoidable schema addition must remain in `src/app/migrations.zig`.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox retry|outbox dead|outbox retention|outbox replay|outbox metric|outbox backpressure'` | pass (exit 0) |
| Full host verification | always | `make tagline-host-ci` | pass (exit 0) |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass (`errors: 0`, `issues: []`, `ok: true`, `warnings: 0`) |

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

- Retryable publish failure updates only the currently leased row; wrong or
  stale lease tokens cannot move a row, increment attempts, or overwrite its
  diagnostic error. Permanent failure and exhausted retry budget transition to
  `dead` and clear lease metadata; neither is immediately reclaimed.
- Backoff arithmetic handles attempt zero/one, maximum delay clamping,
  jitter bounds, negative/overflowing timestamps, and random-source failure
  without producing an immediately-ready hot loop.
- Restart/recovery of a processing lease remains compatible with the retry
  policy; a reclaimed event keeps its stable `event_id`, and the next retry
  delay is based on persisted attempts rather than an in-memory counter.
- Retention is cutoff-inclusive/exclusive by an explicitly tested boundary,
  affects delivered rows only, is bounded, and leaves pending/processing/dead
  rows untouched. Replay is bounded, preserves payload/identity, clears stale
  delivery metadata, and makes rows claimable exactly once per request.
- Queue-limit admission is atomic under concurrent callers; at capacity it
  reports backpressure without partial writes, leaks, or silently dropping a
  committed event. Empty queues and repeated cleanup/replay calls are safe.
- Metrics count each observed publish result and fenced/limit outcome once;
  snapshot reads are race-safe while the worker is active and remain valid
  after stop/deinit. Allocated rows/batches/errors are released on SQL,
  allocation, and shutdown failures.

## Remaining limitations

- ADR-003 does not define exact retry constants, jitter distribution, maximum
  attempts, retention duration, replay authorization, queue limit, metric
  names, or whether metrics are durable. Coding must choose bounded defaults,
  expose deterministic injection points, and document those choices in its
  handoff; a choice that changes enqueue ownership or requires external state
  is out of scope.
- The current relay uses one mutex-backed `Db` and a worker thread. Coding must
  preserve the existing claim/publish/conditional-update ordering and avoid
  running repository work from libuv callbacks. Server composition-root
  startup remains excluded unless its lifecycle can safely stop the relay before
  `App.deinit`.
- No separate guide, reference page, or ADR is planned: ADR-003 and this
  slice plan remain the sources of truth. If replay/retention becomes a
  reusable operator-facing API, the coding role should add the appropriate
  documentation and run `dokku nav`.
- No UI paths are in scope, so `cd ui && npm test` does not apply.

## Slice sizing

This remains one reviewable slice: retry/dead transitions, retention/replay,
backpressure, and metrics all modify the same relay result state machine and
must be reviewed together to verify fencing, attempt accounting, and cleanup.
The implementation should stay within the repository/relay/test modules and a
few hundred changed lines; if operator API or schema work expands beyond that,
stop and propose a follow-up slice rather than broadening this one silently.
