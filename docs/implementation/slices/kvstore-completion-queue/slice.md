# Implementation slice: kvstore-completion-queue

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

Expose a reusable host-neutral CompletionQueue for AsyncStore completions, with thread-safe post, owner-thread drain, deinit cleanup, and tests for accepted and rejected completion delivery.

## Requirement IDs

ADR-002 §3,§6,AsyncStore client API

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §3 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the asynchronous adapter remains host-neutral and delivers completions through a host-loop boundary. The §3 reference is narrative rather than a literal heading. | `kvstore/src/async.zig` owns the existing `AsyncStore`, `Completion`, and `PostFn` ABI. Add the reusable `CompletionQueue` to the `kvstore_async` public module without importing libuv, QuickJS, or application code. Document the host-loop adapter contract in `kvstore/README.md`. | Queue tests post completions from worker-like concurrent callers, verify no callback runs during `post`, and drain callbacks only from the owner thread. A boundary inspection confirms the queue has no host-runtime imports. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-completion-queue --summary all` passes twice, and the queue API compiles through the existing `kvstore_async` build module. |
| ADR-002 §6 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Context/Decision/Consequences: bounded asynchronous storage must be safe to integrate with a host loop and must make worker/completion lifecycle ownership explicit. | `kvstore/src/async.zig` and the existing `AsyncStore` client contract in `kvstore/README.md`; `CompletionQueue` owns only accepted `Completion` envelopes and uses `Completion.deliver`/`Completion.deinit` for terminal ownership. | Tests cover bounded admission, concurrent post/drain, owner-thread delivery, deinit cleanup of accepted completions, and completion ownership when posting is rejected. Existing AsyncStore tests remain green. | Focused queue tests show accepted completions are delivered exactly once, rejected posts are not retained or delivered by the queue, and deinit releases every accepted completion without a leak or double free. |
| AsyncStore client API | Existing public `PostFn`, `Completion`, `Completion.deliver`, `Completion.deliverDropped`, `AsyncStore.drainDropped`, `close`, and `deinit` implementations in `kvstore/src/async.zig`, plus the asynchronous-worker contract in [`kvstore/README.md`](../../../kvstore/README.md#asynchronous-worker). | Keep `PostFn` compatible so a queue instance can be passed directly as `AsyncStore.init(..., CompletionQueue.post, queue, ...)`. Define the client-facing `CompletionQueue.init`, `post`, owner-thread `drain`, and `deinit` behavior in the async module and README. | Add direct queue tests and an AsyncStore integration test using the queue to prove accepted delivery and a rejected post followed by `AsyncStore.drainDropped`; verify callback context and result cleanup on both paths. | The focused package test run passes with a queue-backed AsyncStore client, including accepted delivery, rejected delivery, repeated drain/deinit, and queue-full/closed rejection. |

## Scope

### Included

- A public, host-neutral `CompletionQueue` in the `kvstore_async` module with a
  fixed capacity, a thread-safe `post` callback compatible with `PostFn`, an
  owner-thread `drain`, and idempotent `deinit` cleanup.
- Queue ownership rules: a successful post transfers the `Completion` into the
  queue; `drain` invokes `Completion.deliver` exactly once on the owner thread;
  a rejected post returns `false` without retaining or invoking the completion,
  leaving the caller (including `AsyncStore`'s dropped-completion path) to
  release it; deinit releases accepted-but-undrained completions.
- Focused tests in the existing async test target (or a package-local queue
  test target wired into the same `zig build test` step) for accepted posts,
  rejected posts, capacity/closed behavior, concurrent posting, owner-thread
  delivery, and cleanup.
- `kvstore/README.md` documentation for constructing the queue, passing its
  `post` function to `AsyncStore`, draining/cancelling accepted completions,
  and ordering queue/store shutdown.

### Excluded

- Changes to SQLite operations, request admission, worker scheduling, result
  representations, or `AsyncStore`'s existing `PostFn` ownership semantics.
- Direct libuv, QuickJS, MQTT, LoRaWAN, or application integration. Existing
  QuickJS-specific poster helpers may remain; this slice provides the shared
  host-loop-neutral primitive they can adopt later.
- A blocking queue, unbounded completion storage, callback execution from
  `post`, or a queue that invokes callbacks after `deinit`.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-completion-queue --summary all`; repeat the command; `zig fmt --check kvstore/src/*.zig kvstore/build.zig`; inspect `CompletionQueue` for thread-safe post, owner-only drain, bounded storage, and no host-runtime imports; run `git diff --check`. | Pass: both test runs passed 53/53 tests; format and diff checks passed; source inspection confirmed mutex-protected bounded post, owner-thread drain/deinit assertions, and no host-runtime imports. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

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

- Posting to a full queue or a queue after `deinit` returns `false` without
  retaining the completion or calling its callback; the caller remains
  responsible for the rejected completion according to the AsyncStore API.
- Concurrent posts must serialize safely with owner-thread drain; each
  accepted completion is delivered once, and no completion is lost or
  delivered twice at the drain boundary.
- Draining an empty queue is a no-op and repeated drain is safe. Deinit with
  accepted undrained completions must release their result buffers and queue
  storage exactly once; repeated deinit must remain safe.
- A queue-backed AsyncStore must preserve the existing failed-`PostFn` behavior:
  AsyncStore records the rejected completion, closes admission, and the owner
  calls `AsyncStore.drainDropped()` to invoke the completion's dropped path.
- Shutdown must not destroy queue memory while a concurrent `post` is inside
  the mutex. The documented owner ordering must keep the queue alive until
  accepted completions are drained or explicitly cancelled, then deinitialize
  the queue and AsyncStore in a safe order.

## Remaining limitations

- The supplied ADR references §3 and §6 narratively; this plan maps them to
  the asynchronous host-loop and lifecycle requirements in its Decision and
  Consequences text, consistent with the predecessor async-worker slice.
- The exact public method signatures beyond the existing `PostFn` ABI are not
  prescribed. The coding role should keep the smallest coherent API: an
  allocator/capacity initializer, `post`, owner-thread `drain`, and `deinit`,
  with stable boolean rejection rather than a new submission error set.
- The current AsyncStore and QuickJS tests contain private poster queues. This
  slice does not require rewriting every existing test or integrating QuickJS;
  the coding role should add one queue-backed client test and leave broader
  adoption for a later cleanup unless the implementation can do so without
  widening scope.
- Validation is expected to use the compiler available in the session; ADR-002
  targets Zig 0.17, while prior package evidence used Zig 0.16.0. Record the
  observed version and do not claim unverified 0.17 compatibility.
- The UI test gate does not apply because no `ui/` paths are in scope.

## Slice sizing

This is one reviewable slice: the queue API, its ownership/lifecycle contract,
and the AsyncStore client integration are one small boundary. Splitting
accepted delivery from rejected delivery would prevent an end-to-end check of
the `PostFn` ownership protocol; SQLite and QuickJS behavior remain excluded.
