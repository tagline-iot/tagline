# Implementation slice: outbox-quickjs-bridge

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

</details>
<!-- docs-nav:end -->

## Objective

Expose safe QuickJS transactional outbox and enqueue operations through the standalone QuickJS module, enforcing capability authorization, quotas, event validation, and buffer ownership.

## Requirement IDs

ADR-003 QuickJS integration,slice 7

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Public boundary | [ADR-003 Public boundary](../../../adr/0003-transactional-outbox.md#public-boundary) requires QuickJS to use a host-controlled API, never receive SQL/SQLite handles, preserve same-connection transaction ownership, enforce tenant/destination/size/quota checks, copy payload buffers, and avoid holding a transaction across arbitrary awaits. | `kvstore/src/root.zig` and `kvstore/README.md` provide the existing synchronous `Store.beginTransaction`, `Transaction.put/delete/enqueue/commit/rollback`, package-local outbox schema, and terminal ownership contract. The standalone adapter in `quickjs/src/kvstore.zig`, `quickjs/src/root.zig`, `quickjs/build.zig`, and `quickjs/README.md` owns QuickJS values, host-issued capabilities, validation, quotas, and lifecycle. Keep SQLite types private to `kvstore`; do not use the application `src/app` outbox connection. | Add adapter-facing tests for a host-issued authorized transaction, atomic KV-plus-event commit, rollback and terminal errors, rejected unauthorized/malformed/oversized events, copied `Uint8Array`/string buffers, GC/finalizer cleanup, close/deinit, and injected commit failure. Preserve existing async collection, quota, lifecycle, standalone FFI, and example tests. | A QuickJS script can perform only the bounded host-authorized synchronous transaction/enqueue operations; a committed KV mutation and outbox row are visible together after reopen, while every denial/failure rolls back and leaves no usable transaction or leaked rooted value. Source inspection shows no SQLite handle or arbitrary SQL crosses the adapter boundary. |
| slice 7 | [Implementation queue](../../SLICES.md) defines this slice as the QuickJS bridge after `outbox-transaction-api`: authorized bounded transaction/enqueue commands with quotas and buffer-ownership tests. The completed predecessor transaction API and existing QuickJS capability/quota/lifecycle behavior are compatibility inputs. | Extend the standalone `quickjs` adapter and its package build/tests only as needed; expose a synchronous transaction handle or equivalent bounded command object whose implementation delegates to the public `kvstore.Transaction`. Update the public adapter documentation for method signatures, authorization, limits, validation, ownership, and no-await lifetime. | Focused QuickJS tests plus the full standalone package suite and the predecessor `kvstore` suite. Tests must exercise boundary values and all terminal/resource paths, not just a successful script. | `cd quickjs && zig build test --global-cache-dir /tmp/tagline-quickjs-outbox --summary all` and `zig build quickjs-example-test --global-cache-dir /tmp/tagline-quickjs-outbox --summary all` pass; `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-outbox --summary all` remains green; formatting, source-boundary inspection, and `dokku check --format json` pass. |

## Scope

### Included

- Add the smallest standalone QuickJS public surface for beginning a bounded
  synchronous transaction and issuing authorized KV mutations plus `enqueue`.
  The bridge must delegate to the existing same-connection `kvstore.Transaction`
  and expose no SQLite pointer, SQL string, or application database handle.
- Make authorization host-controlled: JavaScript receives only a capability-
  bound transaction/command object, cannot select another tenant or collection,
  and cannot broaden the capability by supplying a token, tenant, destination,
  or other authority at call time. Document the chosen concrete destination or
  event-policy representation and reject missing/invalid authorization before
  storage work.
- Add explicit bounded policy for event identity, destination, event type,
  aggregate identity, payload bytes, per-request/per-transaction event count or
  bytes, and any aggregate queued budget needed by the adapter. Reuse the
  existing `QuotaPolicy`/error conventions where appropriate and distinguish
  authorization, validation, and quota failures at the JS boundary.
- Validate event fields before starting or mutating the underlying transaction:
  reject empty or NUL-containing text where the policy requires text, malformed
  values, overlong fields, invalid payload types, and limit overflows; accept
  binary and empty payloads where the core contract permits them.
- Copy every JavaScript string/`Uint8Array` field before it can be retained by a
  transaction or passed across a callback boundary. Mutation of source arrays
  after `enqueue` must not alter the committed event. Rooted JS values and
  native transaction state must be released exactly once on commit, rollback,
  operation error, allocation failure, GC finalization, close, and deinit.
- Keep the transaction synchronous and bounded: do not expose a Promise-based
  transaction handle or allow it to survive an arbitrary JavaScript `await`.
  Preserve existing async collection APIs and their completion/lifecycle rules.
- Update `quickjs/README.md` and, where the core public contract is referenced,
  the QuickJS integration section of `kvstore/README.md`; do not create a new
  ADR unless implementation uncovers a decision that changes ADR-003.

### Excluded

- Changes to the application `src/app` outbox/repository/relay, root
  application database, transport adapters, retry/dead-letter policy, or
  libuv event-loop integration. The standalone package-local outbox remains the
  only database participating in this atomicity claim.
- Arbitrary SQL/SQLite access, cross-database or external-service atomicity,
  nested transactions/savepoints, long-lived transactions across awaits, and a
  second transaction implementation in the core `kvstore` package.
- Relay claims, delivery, retries, metrics, retention, backpressure beyond the
  bridge's admission quotas, and a general-purpose JavaScript outbox reader.
- UI changes; no `ui/` gate applies.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | Run the focused QuickJS bridge tests through `cd quickjs && zig build test --global-cache-dir /tmp/tagline-quickjs-outbox --summary all`; run the checked-in example with `zig build quickjs-example-test --global-cache-dir /tmp/tagline-quickjs-outbox --summary all`; rerun the predecessor suite with `cd ../kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-outbox --summary all`; run `zig fmt --check` on changed Zig files, inspect that the adapter exports no SQLite/SQL handle, record `zig version`, and run the docs gate. | pass: QuickJS 18/18, examples 3/3, kvstore 47/47, formatting, boundary inspection, and docs gate all passed; bridge test verifies reopened metadata, binary/empty payloads, fixed destination, and copied buffers |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors=0`, `issues=[]`, `ok=true`, `warnings=0` |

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

- Successful commit makes the authorized KV mutation and exactly one valid
  outbox event durable together; reopening through the public `kvstore` API
  observes both. Explicit rollback, validation/quota/authorization failure,
  duplicate event identity, operation failure, and injected commit failure
  expose no partial KV row or event.
- `beginTransaction` rejects a second active transaction on the same store;
  commit and rollback are caller-owned terminal operations; repeated terminal
  calls or mutation after finalization return stable errors. Closing/deinitializing
  the bridge with an active transaction rolls it back before the store closes.
- Mutate every source string/`Uint8Array` after enqueue and before commit;
  verify exact event metadata and payload bytes, including empty, embedded-zero,
  and non-UTF-8 payloads. Verify failed allocations and rejected calls free
  copies and rooted values without poisoning later transactions.
- Exercise capability denial for another tenant/collection and any
  unauthorized destination/event policy, malformed/empty/NUL/overlong fields,
  invalid payload values, per-event and aggregate quota boundaries, and integer
  overflow in byte/count accounting. Denials must happen before SQLite work.
- Exercise QuickJS GC/finalizers, collection/transaction objects outliving
  `Runtime.close` or `Runtime.deinit`, repeated close/deinit, and no callback or
  Promise retention after terminal completion. The adapter must not dereference
  a freed runtime or close the store while a transaction remains active.
- Verify no asynchronous await can retain an open SQLite transaction: the
  public transaction methods are synchronous and bounded, and existing async
  collection completion tests remain green.

## Remaining limitations

- ADR-003 specifies the safety boundary but not concrete JS names, event field
  limits, destination authorization shape, error strings, or whether the host
  supplies a store/transaction factory versus a runtime method. Coding should
  choose the smallest API consistent with the existing host-issued
  `Capability`/`QuotaPolicy`, document those choices, and test them. If the
  choice would weaken tenant/destination/size/quota enforcement, stop and ask
  the owner.
- The existing `Capability` binds tenant and collection identity and stores an
  opaque token, while the current async adapter intentionally does not expose
  the token to JavaScript. The coding role must decide how the outbox
  destination/event authorization is represented without making the token a
  script-supplied bearer credential; a fixed host-issued allowlist or an
  equivalent immutable policy is expected.
- The existing `kvstore.Transaction.enqueue` copies through SQLite during a
  synchronous call, but the bridge still owns conversion buffers and must test
  their lifetime independently. Do not claim asynchronous buffer safety merely
  from SQLite's bind behavior.
- Exact focused test filtering syntax and the available compiler version must
  be observed by later roles; planning did not run package tests, formatting,
  or the docs gate.
