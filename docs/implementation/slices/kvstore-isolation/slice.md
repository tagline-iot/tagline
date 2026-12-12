# Implementation slice: kvstore-isolation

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

Implement tenant and collection capabilities, quota enforcement, queued-memory limits, and consistent authorization-denial tests for QuickJS storage access.

## Requirement IDs

ADR-002 §10,S08

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §10 | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Decision/Consequences: QuickJS access is capability-scoped, tenant permissions are explicit and never implicitly shared, and QuickJS receives neither arbitrary SQL nor SQLite handles. ADR-002 has no literal §10 heading, so this narrative text and the S08 queue entry are the operative source. | Extend `kvstore/src/quickjs.zig` capability/state boundary; keep the synchronous `Store` and SQLite handles private. Update `kvstore/README.md` with tenant/collection and denial semantics. | Real QuickJS tests for same-tenant/different-collection, different-tenant/same-collection, forged or unbound capability, wrong receiver, closed runtime, and authorization denials that do not enqueue or touch storage. | Repeated package tests show every unauthorized operation fails with the documented stable authorization error/rejection and no cross-tenant or cross-collection read/write is observable. |
| S08 — tenant and collection capabilities | [Implementation queue](../../SLICES.md) defines this slice as tenant/collection capabilities and denial tests after S07; S07's [plan](../kvstore-quickjs/slice.md) explicitly defers tenant-aware policy and cross-tenant denial matrices to S08. | Add an immutable host-issued tenant identity plus fixed collection identity to the QuickJS capability; bind it before exposing the JS object. If a shared authority/ledger is needed, keep it host-owned and opaque to JS. | Construct capabilities for multiple tenants and collections, mutate/reuse caller input after construction, attempt guessed collection names and forged JS objects, and verify each bound object can address only its own namespace. | Focused QuickJS tests pass for the complete denial matrix and source inspection finds no script-controlled tenant/collection lookup or raw capability widening. |
| S08 — quotas and queued-memory limits | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Context/Consequences require bounded storage and explicit tenant capability enforcement; the S08 queue entry adds quotas and queue-memory limits. No exact quota dimensions or constants are prescribed, so the implementation must expose a small documented configurable quota policy rather than hidden constants. | Extend the QuickJS admission path and, where required for race-free accounting, `kvstore/src/async.zig` queue admission. Account copied request bytes before enqueue, reserve/release on every accepted, rejected, completed, dropped, and shutdown path, and associate reservations with the host-issued tenant capability. | Configure small limits and test key/value/request rejection, aggregate queued-memory exhaustion, queue-full interaction, release after completion/cancellation/failed post, and repeated close/deinit without leaked reservations. | Focused tests deterministically reject over-quota submissions before SQLite work, never exceed the configured queued-byte budget, and admit later work after every reservation is released. |

## Scope

### Included

- A host-owned, immutable tenant/collection capability contract layered on the
  existing QuickJS collection object. The tenant and collection are fixed before
  JavaScript receives the object; script input cannot select another tenant or
  collection.
- A documented, configurable quota policy with stable authorization/quota
  errors. At minimum it must bound copied request/key/value bytes and aggregate
  queued bytes per tenant/capability, with accounting that is atomic with queue
  admission and released on every terminal path.
- The smallest async-worker API change needed to make queued-memory accounting
  race-free and preserve existing queue-count, completion, and ownership
  semantics. Keep the SQLite worker and QuickJS runtime boundary intact.
- Focused real-runtime tests covering successful same-capability access and a
  matrix of authorization, quota, queue-memory, failed-post, cancellation,
  close, and repeated-deinit denials. Update the package README as the owning
  reference for the selected limits and lifecycle rules.

### Excluded

- Protocol-specific tenant policy, application authentication, LoRaWAN/MQTT
  integration, replication, retries, crash recovery, or changes under `src/`.
- Arbitrary SQL, SQLite handles, a script-visible tenant registry, dynamic
  collection lookup, or a general authorization framework outside QuickJS
  storage capabilities.
- Unbounded database usage metering or background quota reclamation. This slice
  enforces admission/request and queued-memory limits that can be proved at the
  adapter boundary; durable storage accounting not specified by ADR-002 remains
  out of scope.
- Changes to the synchronous core's key/value semantics or the existing
  completion ownership contract except additive admission/accounting hooks.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build quickjs-test --global-cache-dir /tmp/tagline-kvstore-isolation-focus-a --summary all` and repeat with a separate cache; then `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-isolation-full --summary all`, `zig version`, `zig fmt --check src/*.zig build.zig`, `git diff --check`, and targeted source inspection of capability, queue-accounting, and SQLite boundaries. | pass: both independent QuickJS runs passed 10/10, the full package passed 45/45 after added lifecycle and batch-reservation tests, Zig 0.16.0, formatting and diff checks passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors: 0`, `issues: []`, `ok: true`, `warnings: 0` |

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

- Invalid, empty, malformed, forged, or caller-mutated capability
  inputs must fail before queue admission; no SQLite operation or quota
  reservation may be created for them. Wrong receivers and guessed tenant or
  collection names must use the same documented authorization-denial contract.
- Same collection names across tenants and different collections within one
  tenant must remain disjoint even when requests are concurrent; tenant and
  collection identity must be copied or otherwise remain valid after the host
  releases its input buffers.
- Requests exceeding key/value/request quotas or the remaining queued-memory
  budget must be rejected without retaining copied payloads. Queue-count full,
  quota exhaustion, and authorization denial must remain distinguishable where
  the public contract promises it, but all authorization failures must be
  consistent across put/get/delete/scan.
- A successful reservation must be released exactly once after posted delivery,
  failed host post, dropped-completion drain, explicit cancellation, worker
  error, queued-request cleanup, close, and deinit. Test both queued and
  worker-in-flight work and repeated lifecycle calls.
- Allocation failure while copying identity, payload, or accounting state must
  release all partial state and leave later authorized submissions usable. A
  failed worker startup must not leave a live capability ledger or queue budget.
- Preserve the predecessor guarantee that QuickJS callbacks run on the host
  thread and SQLite remains worker-owned; no quota lock or denial path may join
  the worker or call into a freed QuickJS runtime.

## Remaining limitations

- ADR-002's supplied “§10” reference is not a literal heading. This plan maps
  it to the ADR's explicit tenant/capability isolation statements and S08 in
  `docs/implementation/SLICES.md`, matching the predecessor planning records.
- ADR-002/S08 does not prescribe quota dimensions, constants, capability token
  shape, or public error names. Coding should choose the smallest configurable
  policy that bounds copied request/key/value and queued-memory bytes, document
  those choices in `kvstore/README.md`, and keep the policy injectable for
  deterministic tests. Escalate only if a durable tenant-storage quota is
  required; that would need a separate schema/accounting decision.
- The current `AsyncStore` has a queue-count bound but no byte accounting, and
  `quickjs.zig` currently binds only a token plus collection. The coding role
  must preserve all S07 tests while adding the accounting seam; do not assume
  the existing fixed queue capacity alone satisfies queued-memory limits.
- Validation evidence so far is Zig 0.16.0; ADR-002 targets Zig 0.17. No UI
  gate applies because this slice changes no `ui/` path.

## Slice sizing

This remains one reviewable slice. Capability identity, admission policy,
queued-byte reservation, and denial tests form one boundary: separating quota
accounting from capability authorization would make it impossible to prove the
same request is checked before it is copied/enqueued. Durable storage quotas and
protocol authorization are independent and remain excluded.
