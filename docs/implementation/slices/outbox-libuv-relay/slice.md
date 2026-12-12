# Implementation slice: outbox-libuv-relay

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

Integrate the outbox relay with libuv wakeups and periodic scans while isolating synchronous SQLite work from the event-loop thread, with lifecycle and responsiveness tests.

## Requirement IDs

ADR-003 libuv integration,slice 5

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Relay flow, slice 5 — libuv wakeups and periodic scans | [ADR-003 Decision and Storage model](../../../adr/0003-transactional-outbox.md#decision) require asynchronous relay publication, short claim transactions, and no blocking SQLite work on the libuv event-loop thread; [SLICES.md](../../SLICES.md) assigns wakeups/scans to this slice. | `src/app/outbox/relay.zig` owns relay policy and worker lifecycle; `src/lib/uv.zig` owns the reusable libuv async-handle wrapper; `src/app/server.zig` is the composition root if the relay is started with the server. Existing `src/app/repository/impl/outbox_repository.zig` and `src/app/outbox/transport.zig` remain the persistence and publication boundaries. | Focused relay tests with a temporary SQLite database and mock transport cover a wake-triggered claim/publish/fenced acknowledgement, a timer-only scan, bounded batches, and worker-thread execution. A loop heartbeat must continue while the worker performs deliberately slow synchronous work. | `make tagline-host-test TAGLINE_TEST_FILTER='outbox relay|libuv async|outbox wakeup'` passes and demonstrates delivery from both wakeup and periodic scan paths while heartbeat callbacks run; `make tagline-host-ci` and the dokku check pass. |

## Scope

### Included

- Add the application-owned relay coordinator and worker thread. The worker
  performs recovery, bounded claims, synchronous transport publication, and
  conditional `event_id`/`lease_token` acknowledgements; it owns no libuv
  handles and never runs on the event-loop thread.
- Add a minimal `uv_async_t` wrapper in `src/lib/uv.zig` (and the existing C
  shim/build wiring only if the translated libuv API cannot safely provide it).
  The loop-thread async callback and periodic `uv_timer_t` callback may only
  signal the worker; they must not call repository methods or transports.
- Provide explicit start/stop/deinit ownership, joining the worker before
  releasing relay state and closing/draining timer/async handles. Make wakeups
  coalescible and safe before start/after stop, and use a configurable scan
  interval, batch limit, and lease duration with deterministic test values.
- Integrate the relay at the application composition root only if the current
  server lifecycle can start and stop it without changing unrelated listener
  behavior. Keep the relay disabled or absent from paths that do not provide a
  running libuv loop.
- Add focused tests and import them from `src/test_root.zig`; use local
  temporary SQLite files and mock transports only.

### Excluded

- Retry backoff/jitter, dead-letter transitions/replay, retention, metrics,
  backpressure, ordering, and QuickJS enqueue/authorization; these are later
  ADR-003 slices.
- Changes to the outbox schema, claim/lease SQL, transport protocol semantics,
  inbound HTTP/MQTT/UDP handlers, or a generic scheduler unrelated to the
  relay.
- Performing SQLite work, network publication, or transport callbacks from a
  libuv timer/async callback; those callbacks are signaling-only.
- External brokers/services, real-time sleeps as the only correctness oracle,
  and UI paths.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox relay|libuv async|outbox wakeup'` | Pass: 10 consecutive runs, exit 0 |
| Full host verification | always | `make tagline-host-ci` | Pass: exit 0 |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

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

- Async/timer initialization or worker-thread creation failure releases every
  already-created handle/state and leaves the loop usable.
- A wakeup arriving while a scan is pending, repeated wakeups, and wakeups
  during shutdown coalesce without spawning extra workers or dereferencing
  freed relay state.
- Empty queues, a full bounded batch, claim/transport/ack errors, and a
  worker-side SQLite failure leave the worker able to process a later wakeup;
  no event is falsely acknowledged.
- Stop while the worker is idle, waiting, scanning, publishing, or returning a
  result joins the worker and drains libuv close callbacks before relay memory
  is released. A second stop/deinit is harmless or rejected explicitly.
- Reopening the database after relay shutdown preserves the outbox state and
  lease semantics; periodic scans do not duplicate active work beyond the
  existing at-least-once contract.
- A loop heartbeat/timer continues to fire while the worker performs delayed
  synchronous repository/transport work, and the test records distinct worker
  and event-loop thread identities.

## Remaining limitations

- ADR-003 does not define relay type names, worker count, scan interval,
  batch/lease defaults, shutdown timeout, or whether the composition root
  starts the relay unconditionally. Coding must choose bounded values, expose
  deterministic injection points for tests, and document them in source and
  the coding handoff.
- The current application has one SQLite `Db` handle and a mutex-backed
  wrapper. The worker may use that handle only through `lib/db.zig`; coding
  must verify shutdown ordering prevents `App.deinit` from destroying it
  first. Opening a second connection or changing database ownership is out of
  scope unless the existing lifecycle makes the worker-safe design impossible.
- The existing libuv wrapper has `Timer` but no `Async`; the implementation
  should prefer a small wrapper over direct C use. Any C shim change must stay
  resource-level and include close-callback coverage.
- No separate guide, reference page, or ADR is required: ADR-003 remains the
  authoritative relay contract and this plan records the slice-specific
  lifecycle policy. Add a reference/architecture page only if the chosen
  public relay API is reused outside the composition root.
- The UI test gate does not apply because no `ui/` paths are in scope.

## Slice sizing

This is one reviewable slice: the relay worker, libuv signaling wrapper, and
start/stop/responsiveness tests are one lifecycle boundary. Splitting wakeups
from scans would leave either half without a runnable relay and would make the
thread-ownership and shutdown guarantees impossible to review independently.
