# Implementation slice: kvstore-quickjs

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

Implement capability-scoped QuickJS storage collections with Promise-based operations, JSON and Uint8Array conversion, and GC-safe runtime lifecycle.

## Requirement IDs

ADR-002 §7,S07

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §7 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: `zig-kvstore` has a capability-scoped QuickJS adapter exposing Promise-based collections; QuickJS must not receive arbitrary SQL or SQLite handles. The ADR has no literal numbered §7 heading, so this Decision text and the S07 queue entry are the operative source. | Add a package-local QuickJS adapter (recommended `kvstore/src/quickjs.zig`) layered over `kvstore/src/async.zig`; expose only host-created capability-bound collection objects and JS methods, never `Store`, SQLite pointers, SQL text, or an unrestricted database object. Update `kvstore/build.zig`/`build.zig.zon` for the selected QuickJS headers/library and `kvstore/README.md` for the JS contract. | QuickJS API tests using a real runtime/context and a deterministic host poster: collection construction with an allowed capability, Promise resolution/rejection for representative put/get/delete/scan operations, denied/unbound collection access, JSON round trips, Uint8Array round trips, and runtime/context teardown with pending work and forced GC. Preserve all core and async tests. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes repeatedly; tests prove no SQLite handle is reachable from JS, every accepted operation settles exactly one Promise, and teardown leaves no pending resolver or completion callback touching a freed runtime. |
| S07 | [Implementation queue](../../SLICES.md) defines this slice as capability-scoped QuickJS collections, Promises, JSON/bytes conversion, and GC-safe lifecycle after S06. The predecessor `AsyncStore` API and README define the available asynchronous ownership/posting seam. | Implement one coherent JS binding module plus its build exports/tests: a host-issued opaque capability binds a collection identity, JS methods submit copied async requests, a host-loop completion converts results and settles Promises, and runtime teardown closes/rejects pending operations before freeing JS values/context state. Keep tenant quotas, cross-tenant policy, queue-memory limits, and protocol integration for S08–S09. | Adapter tests cover capability-bound collection identity, binary and empty inputs, Promise success/error paths, JSON-compatible values and Uint8Array values, malformed/unsupported JS inputs, GC before completion, runtime close with queued/pending requests, repeated teardown, and completion/post rejection. | Focused QuickJS package tests pass twice with formatting, source-boundary inspection, and the documentation gate; a source/API inspection confirms the JS surface contains no arbitrary SQL, SQLite handle, or mutable global capability registry. |

## Scope

### Included

- A standalone QuickJS binding layered over the existing host-neutral async
  worker, with a host-created capability object/token that fixes the backing
  collection before JavaScript receives it. The binding must not accept a
  collection name, tenant ID, SQL statement, or database handle from an
  untrusted script after capability creation unless that value is part of the
  explicitly documented capability contract.
- Promise-returning collection operations for the minimum useful S07 surface
  (put/set, get, delete, and scan/list as supported by the existing async
  API), with exactly one settlement per accepted request and stable rejection
  for submission, storage, conversion, and closed-runtime errors.
- A documented value representation that preserves the distinction between
  JSON-compatible JavaScript values and `Uint8Array`/arbitrary bytes. The
  adapter may use an internal type tag/envelope in the stored bytes, but must
  not change the synchronous core's binary API or expose that envelope to
  callers.
- QuickJS runtime/context integration, including rooted pending Promise
  resolvers and capability/collection objects, finalizer-safe release of
  adapter state, GC coverage, and an owner-controlled shutdown sequence that
  prevents a worker completion from dereferencing a freed runtime.
- Package build wiring, `kvstore/README.md` API/lifecycle documentation, and
  focused tests using a real QuickJS runtime/context plus a deterministic
  host-poster seam.

### Excluded

- Tenant authorization policy beyond the capability presented to this binding,
  quotas, queue-memory accounting, cross-tenant denial matrices, and broader
  isolation controls; these are S08 (`kvstore-isolation`).
- Direct SQLite/SQL exposure, public SQLite handles, arbitrary collection
  lookup from JavaScript, protocol-specific state, replication, retries,
  crash recovery, and throughput benchmarks.
- Changes to the application `src/`, libuv/ZeroMQ transport, or the
  synchronous `kvstore/src/root.zig` storage contract except build-independent
  exports needed to layer the adapter. Direct libuv integration remains the
  host's implementation of the existing `PostFn` seam.
- A general JavaScript transaction API, synchronous storage methods, blocking
  Promise waits, or a guarantee that already-posted host-loop callbacks can
  run after the owner has destroyed the QuickJS runtime.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | not applicable: no `ui/` path changed |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` (repeat); run `zig version`; run `zig fmt --check kvstore/src/*.zig kvstore/build.zig`; inspect QuickJS/SQLite boundaries and Promise settlement/lifecycle tests. | pass (testing pass 10): independently observed Zig 0.16.0; focused QuickJS `8/8` twice; full package `37/37` twice; focused binary-key, capability-rejection, and queued/in-flight lifecycle runs exited 0; formatting, diff, source-boundary, and docs checks pass. Failed-post, JSON/Uint8Array, scan/delete, unsupported input, wrong-receiver, GC/close, repeated deinit, accepted-post cancellation, owner-storage-outliving-runtime, malformed scan conversion, and deterministic queued + worker-in-flight shutdown pass. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors: 0`, `warnings: 0`. |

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

- QuickJS headers/library or the selected Zig FFI declarations are missing or
  incompatible: package configuration must fail clearly, without falling back
  to the application build or silently disabling the adapter.
- Capability construction with an invalid/empty capability or collection name,
  a forged JS object, and a collection method invoked with the wrong receiver
  must reject or throw deterministically without opening a new collection.
- Empty, embedded-zero, non-UTF-8, and large-enough-for-the-queue keys/values
  must preserve bytes. JSON values must round-trip according to the documented
  supported subset; `Uint8Array` must round-trip as a fresh JS byte array, not
  as a borrowed QuickJS buffer. Malformed JSON/tagged bytes and unsupported JS
  values (for example symbols, functions, cycles, or detached buffers if the
  chosen API cannot support them) must reject without enqueueing partial work.
- Every accepted put/get/delete/scan request must settle exactly one Promise,
  including storage errors, queue-full/closed errors, host-post rejection, and
  conversion failures. Rejected submission must release its resolver and any
  copied request state immediately.
- GC before completion, GC after completion delivery, and collection-object
  finalization must not free a resolver still owned by a pending request or
  double-free capability/adapter state. Tests must force collection at these
  points and use an allocator/resource check where practical.
- Runtime/context teardown with no work, queued work, worker-in-flight work,
  and already-posted completions must follow one documented owner sequence:
  stop admission, reject or drain pending Promises, cancel/drain host-owned
  completions, join the async worker, then free rooted JS values and runtime
  state. Repeated close/deinit must be safe, and no completion may call into a
  freed context.
- A failed QuickJS initialization, failed Promise creation/rooting, async
  startup failure, allocation failure, and failed host post must release all
  partial capability, resolver, request, and completion allocations.

## Remaining limitations

- ADR-002 and S07 do not prescribe exact Zig/JS method names, capability token
  shape, collection naming rules, storage encoding, Promise callback ABI, or
  whether a scan returns an array or an async iterator. Coding should choose
  the smallest coherent API compatible with `AsyncStore`, document it in
  `kvstore/README.md`, and test it; these choices do not require a split.
- The repository has no existing QuickJS wrapper or dependency and the local
  package currently depends only on SQLite. The coding role must select and
  pin a QuickJS C API/header source that can be built by the standalone
  package, and record the exact compiler/library evidence. A system-only
  dependency is insufficient for the isolated package gate unless explicitly
  documented and reproducible.
- “Capability-scoped” is intentionally bounded here to host-issued collection
  authority and no script-controlled arbitrary lookup. S08 owns tenant-aware
  policy, quotas, queue-memory limits, and denial matrices; do not duplicate
  those concerns in this slice.
- QuickJS GC and host-loop ordering are runtime-specific. The adapter must
  document that the lifecycle owner controls runtime destruction and must
  drain/cancel posted completions before freeing the context; it cannot make
  arbitrary external host queues safe after ownership has ended.
- Existing package validation uses Zig 0.16.0 while ADR-002 targets Zig 0.17.
  Record the compiler actually run and do not claim 0.17 compatibility without
  that compiler. The UI test gate does not apply because no `ui/` paths change.

## Slice sizing

This is one reviewable slice. Capability-bound object construction, Promise
settlement, value conversion, and runtime teardown form one ownership state
machine over the existing async worker; splitting conversion or GC lifecycle
would leave no independently meaningful end-to-end binding. S08 remains a
separate policy/isolation slice because it changes authorization, quota, and
cross-tenant behavior rather than the QuickJS resource lifecycle.
