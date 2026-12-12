# Implementation slice: kvstore-async-worker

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

Implement the bounded storage worker, copied ownership rules, worker lifecycle and shutdown, and libuv-compatible completion delivery without blocking the event loop.

## Requirement IDs

ADR-002 §3,§6,S06

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| ADR-002 §3 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: `zig-kvstore` has an asynchronous adapter with a dedicated SQLite worker, bounded queue, and host-loop completion delivery; the synchronous core remains independent of libuv and other hosts. | Add an adapter module under `kvstore/src/` (recommended: `async.zig`) that owns the worker, queue, request/completion types, and injected completion-post callback; keep `kvstore/src/root.zig` as the synchronous core and do not import `src/lib`, QuickJS, LoRaWAN, MQTT, or SQLite handles into the public async API. Update `kvstore/build.zig` exports/tests and `kvstore/README.md`. | Adapter tests using a deterministic fake host-loop poster prove SQLite work runs on the worker, completion callbacks are delivered only through the poster, queue capacity is enforced, and the core still builds without host-runtime imports. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes repeatedly, including a test that the caller thread remains usable while a blocked worker operation is pending and that every completion is posted to the supplied host-loop callback. |
| ADR-002 §6 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Context/Decision: storage is binary-safe, transactional, bounded, and safe to integrate with libuv without blocking its event loop; the design accepts worker/Promise lifecycle complexity and a single-writer limit. | The async adapter must serialize all operations through one worker-owned `Store`; it may reuse the existing `Store` API and `BatchOperation` types but must copy all borrowed request bytes before enqueueing and return allocator-owned result bytes/pages whose ownership is explicit. No SQLite connection or statement may be shared with callers or host-loop callbacks. | Tests mutate input buffers immediately after submission, verify copied keys/values/batch fields survive queueing, verify returned values/pages remain valid until released, and exercise operation errors, allocation failure/backpressure, and worker/host shutdown ordering without leaks or double completion. | Repeated package tests pass; source inspection finds no public SQLite pointer or borrowed request retained after submission; focused tests demonstrate the event-loop poster is never called synchronously from submission and no worker join occurs on the host-loop callback path. |
| S06 | [Implementation queue](../../SLICES.md) defines this slice as the bounded storage worker, ownership rules, lifecycle, and libuv completion delivery after `kvstore-scans-ttl`; predecessor `Store`/README/build/tests are the current implementation boundary. | Implement one coherent async facade over the existing API: bounded queue with explicit full/closed errors, copied request envelopes, one dedicated worker and one SQLite `Store`, a host-loop-compatible `post` callback for completions, idempotent close plus worker join, and deterministic rejection/draining of submissions during shutdown. Add public API documentation and focused package tests. | Tests cover put/get/batch/scan or another representative read and write, queue full, worker operation failure, close-before-submit, close-while-queued, close after worker error, repeated close, caller-buffer mutation, result/page cleanup, and completion delivery through a fake event-loop poster. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes twice; `zig fmt --check` passes for changed Zig files; `dokku check --format json` reports zero errors/issues; boundary checks show the adapter remains standalone and does not block the host-loop callback. |

## Scope

### Included

- A package-local asynchronous adapter layered over the existing synchronous
  `Store`, with one worker thread and one worker-owned SQLite connection.
- A fixed-capacity request queue whose admission is non-blocking and whose
  full/closed result is explicit; queue storage and request payloads are owned
  by the adapter after successful submission.
- Copied ownership for binary keys, values, prefixes, cursors, and batch
  operation payloads. Results are copied into caller/operation-owned memory
  and provide a clear release operation for values and scan pages.
- A host-loop-compatible completion seam: the worker packages a completion
  and invokes an injected `post` function, while the host decides how to map
  that post to `uv_async_send`/equivalent. The adapter must not call user
  completion code directly on the worker or import libuv.
- Worker startup, normal drain-and-stop shutdown, rejection of new work after
  close begins, cleanup of queued requests and completions on failure, and
  idempotent lifecycle behavior.
- Focused tests and `kvstore/README.md` documentation for API signatures,
  queue bounds, ownership, callback-thread rules, errors, and shutdown.

### Excluded

- QuickJS Promise bindings, capability/tenant enforcement, quotas, protocol
  adapters, retries, replication, crash recovery, and throughput benchmarks;
  those are S07–S10 or ADR open-validation work.
- Changes to `src/lib/uv.zig`, `src/cshim/lw_uv.*`, the application server, or
  the existing synchronous SQLite implementation unless a minimal package
  build hook is required. The async package contract must stay host-neutral.
- A blocking `submit` that waits for queue space, arbitrary user callbacks on
  the worker thread, shared SQLite handles, unbounded buffering, or a second
  read pool.
- A guarantee that a completion can run after the adapter has been destroyed;
  shutdown must define and test how pending queued work and posted-but-not-run
  completions are handled.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all`; repeat the command; run `zig version`; run `zig fmt --check kvstore/src/*.zig`; inspect that the async facade has no public SQLite handles, no forbidden host imports, bounded queue admission, and no callback execution on the worker thread. | pass: both runs passed 29/29; Zig 0.16.0; formatting, boundary scan, and diff check passed; added startup-failure allocator cleanup coverage |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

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

- Opening the worker database fails: startup must report the error, release
  the partially opened `Store`, queue, thread state, and copied payloads, and
  never accept a request through a half-started worker.
- Queue admission at capacity returns a stable backpressure/full error without
  blocking the submitting thread or retaining the rejected request. A closed
  or stopping worker rejects new requests deterministically.
- Every successful submission owns independent copies of all request bytes;
  mutate/free the caller's buffers immediately and verify the worker still
  sees the original bytes, including empty, embedded-zero, and non-UTF-8 data.
- Worker operation errors produce exactly one completion with the mapped
  error, release operation-local allocations, and allow later queued work or
  a clean shutdown according to the documented policy.
- The host-loop post function is the only completion handoff. It must not be
  invoked inline by submit, and completion user code must run on the host
  loop rather than the storage worker. If posting fails, the adapter must
  define whether it records/delivers a terminal error or closes; no completion
  may be silently leaked.
- Normal close stops admission, drains or explicitly cancels queued work,
  waits for the worker to finish its SQLite operations, closes the worker's
  `Store`, and frees queue/result/completion state. Repeated close is safe.
- Close during queued work and close after a worker/host-post failure must not
  deadlock, join the worker from itself, double-free copied payloads, or call a
  completion after its documented lifetime. Tests must cover both no queued
  work and a queue containing at least one pending request.
- Returned `get` buffers and `ScanPage` values/cursors remain caller-owned
  after the completion callback and are released exactly once; statements and
  transactions remain worker-local and are finalized on success and failure.

## Remaining limitations

- ADR-002 and S06 do not prescribe exact Zig type or method names, queue
  capacity, callback ABI, or post-failure policy. The coding role should make
  one small coherent choice, expose the capacity and stable errors, document
  it in `kvstore/README.md`, and test it. This is not a reason to split the
  slice because these choices are coupled by the worker lifecycle.
- “libuv-compatible” is interpreted as an injected host-loop posting seam,
  not a direct libuv dependency: the current standalone `kvstore` build has
  no libuv module, while ADR-002 explicitly keeps the core host-independent.
  A later application integration may adapt the seam to `uv_async_send`.
- The exact guarantee for completions already posted to a host loop when
  `close` returns must be stated by the implementation and tested with the
  fake poster. If that requires host-loop ownership or cancellation APIs not
  available in this package, stop and ask the owner rather than adding a
  second integration slice here.
- Existing evidence uses Zig 0.16.0 while ADR-002 targets Zig 0.17; record the
  compiler actually used and do not claim 0.17 compatibility without it.

## Slice sizing

This is one reviewable slice: the queue, copied envelopes, worker-owned
`Store`, completion posting, and shutdown are one ownership/lifecycle state
machine. Splitting queueing from completion or shutdown would leave each half
without an end-to-end proof and would duplicate the public adapter contract.
