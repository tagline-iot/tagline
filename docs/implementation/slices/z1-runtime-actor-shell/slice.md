# Implementation slice: z1-runtime-actor-shell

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

Establish the Pigeon-ready bounded actor/application shell with lifecycle cleanup, admission limits, copied tenant-aware envelopes, restart hooks, and deterministic shutdown without accepting Pigeon traffic.

## Requirement IDs

ADR-0004 §Z1,ADR-0004 invariants 3/4,LUA-ACTOR,FIX-TENANTS

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0004 §Z1; ADR-0004 invariants 3/4 | `pigeon-lns-zig-rewrite/ADR-001-zig.md` §Decision, §Invariants 3–4, and the Z1 row require a bounded application shell, actor lifecycle, restart/recovery hooks, durable-state authority, and no Pigeon traffic at this stage. | Application composition in `src/app.zig` and `src/app/server.zig`; reusable transport/runtime boundary in `src/lib/actor/actor.zig`; existing ZeroMQ ownership in `src/lib/zeromq.zig`; test registration in `src/test_root.zig`. | Lifecycle tests for spawn/start failure cleanup, callback failure/restart hook, stop/join, repeated deinit, and application shutdown ordering; a shell-level test proves no Pigeon listener is created. | Focused host tests show every started actor is joined and every owned socket/context is closed on normal and failed startup/shutdown, while the application shell starts without binding a Pigeon protocol endpoint. |
| LUA-ACTOR | Lua actor-runtime authority is `pigeon-lns-lua/docs/lorawan/implementation/areas/actor-runtime.md` (ACT-001, ACT-003–018, ACT-021–022), with implementation/tests in `pigeon-lns-lua/lib/actor/{message,mailbox,system,worker_lifecycle,tenant_supervisor}.lua`, `pigeon-lns-lua/lib/messaging/{envelope,process_contract}.lua`, and focused actor lifecycle/mailbox/recovery tests. | `src/lib/actor/actor.zig` owns the bounded message/worker primitive; `src/app.zig` or a new application runtime module owns policy hooks, limits, and composition. Keep protocol/business semantics out of `src/lib`. | Envelope validation/negative cases; copied-data-after-send; deterministic mailbox/admission-full behavior; handler failure invokes the configured hook without leaking a worker; restart/reload hook and drain/stop ordering; metrics/counters where exposed. | A sender can never retain borrowed caller bytes or block indefinitely on an unbounded queue; full admission returns a typed deterministic result, failure/restart hooks are observable, and shutdown leaves no live worker. |
| ADR-0004 invariants 3/4; FIX-TENANTS | ADR-001 invariant 3 scopes every relevant actor key/message/event by tenant; invariant 4 requires restart to reload committed state and retries to preserve identity. Z0’s `TENANTS-001`/`TENANTS-002` rows and `pigeon-lns-lua/lib/actor/{actor_key,durable_identity}.lua` define valid tenant IDs, tenant-scoped keys, and collision isolation. | `src/lib/actor/actor.zig` envelope and actor addressing; `src/app.zig`/application runtime composition for tenant binding and restart hooks. Do not add tenant/device repositories or protocol routing here. | Valid/empty/oversized tenant IDs; two actor keys/messages with equal resource data but different tenants remain distinct; tenant mismatch is rejected before behavior; `message_id` survives retry/restart hook; committed-state reload is represented by an injected application callback rather than in-memory actor state. | Focused tests prove tenant identity is mandatory, copied, and checked at the actor boundary; same payload/resource in two tenants cannot share an actor address or cross-deliver, and retry/restart callbacks receive the original message identity. |
| ADR-0004 invariants 3/4; FIX-TENANTS (negative/restart evidence) | Z0 parity ledger `docs/implementation/slices/z0-baseline-fixtures/PARITY_LEDGER.md` rows `TENANTS-001`, `TENANTS-002`, `DURABLE-001`, `DURABLE-002`, `DURABLE-003`, plus the actor message identity contract, constrain the shell evidence. | New/changed actor and application tests only; use injected fake load/restart/clock hooks so this slice does not implement domain persistence. | Malformed envelope, unsupported version, missing tenant, queue full, callback failure, restart, stop with queued work, and restart after committed-state callback. | The focused test command passes repeatedly and explicitly reports bounded capacities, failure cleanup, identity preservation, and no traffic listener. |

## Scope

### Included

- Extend the existing ZeroMQ actor boundary into a bounded, application-ready
  shell: explicit limits for envelope size, identifiers, mailbox/admission,
  and any in-flight/restart bookkeeping; typed rejection for invalid or full
  submissions; and copied message data whose lifetime is owned by the runtime
  through delivery.
- Preserve mandatory tenant identity and message identity at every actor
  boundary. Bind or validate tenant-scoped actor addressing so equal resource
  identifiers from different tenants cannot cross-deliver.
- Add application-owned lifecycle composition around the actor system, with
  startup error cleanup, failure/restart hooks, optional injected reload/load
  hooks, deterministic drain/stop, worker joins, and idempotent shutdown.
- Wire the shell into the application only far enough to establish ownership
  and cleanup. Keep Pigeon/Semtech/LoRaWAN/management traffic disabled for this
  slice; existing unrelated health behavior is not a new actor ingress.
- Add focused Zig tests at the actor and application composition boundaries,
  and source comments/API documentation for selected bounds, ownership, and
  callback-thread/lifetime guarantees.

### Excluded

- Typed KV envelopes, migrations, repositories, indexes, SQLite reload logic,
  transactional outbox, relay retry/dead-letter policy, and durable domain
  state. The next Z1 slices own those contracts; this shell only exposes
  injected hooks and proves their ordering/identity behavior.
- Pigeon protocol codecs, Semtech UDP ingress, LoRaWAN handling, tenant/device
  resolution, OTAA/join, actor fencing against a real durable owner, HTTP
  management routes, and deployment/process isolation.
- Unbounded blocking sends, shared ZeroMQ sockets across threads, borrowed
  caller buffers retained after submission, or automatic restart loops without
  a bounded policy and observable hook result.
- New architecture/ADR/reference documents: ADR-0004 and the Lua actor
  architecture page remain the authoritative design sources. Add a reference
  page only if coding exposes a reusable public configuration/message contract
  that cannot be accurately documented in source comments and this slice plan.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | N/A — no `ui/` changes |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='actor|application owns|tenant-aware|restart|shutdown|admission|maximum accepted|stale pid'`; repeat the focused command, then run `make tagline-host-ci` | Passed twice; independent `zig build` focused run passed; `make tagline-host-ci` passed |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed: `errors=0`, `issues=[]`, `ok=true`, `warnings=0` |

## State

- Status: `ready_for_owner_review`
- Owner review: `architecture pass`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Spawn failure at each allocation/socket/thread/registry step releases every
  partially initialized resource and does not leave a PID that can be sent.
- Invalid version, empty/oversized identifiers, missing tenant, malformed
  envelope, and oversized payload are rejected before queue admission; no
  behavior callback runs for rejected input.
- Admission at the configured mailbox/system limit returns a stable full or
  overload error without indefinite sender blocking and without retaining the
  rejected caller buffers. Control/stop messages must remain deliverable when
  the ordinary quota is full if the chosen policy reserves capacity.
- Mutating or freeing the caller's message slices immediately after `send`
  must not change what the actor observes, including empty, embedded-zero,
  and non-UTF-8 payloads. All decoded/queued data is released on delivery,
  rejection, activation failure, and shutdown.
- A behavior error invokes the configured failure/restart hook, does not leave
  a live thread hidden from the system, and does not silently retry forever.
  If restart is supported in this shell, the hook receives the stable
  `message_id` and tenant identity and reload is delegated to the injected
  application callback; no uncommitted in-memory state is treated as durable.
- Stop with queued work has a documented drain/drop policy; stop and deinit
  join every worker before closing sockets/context, are safe when repeated, and
  do not deadlock if called after startup or callback failure.
- Application init failure unwinds actor shell before database/ZeroMQ resources
  that depend on it; application deinit uses deterministic reverse ownership
  order. A restart/reopen test verifies the shell can be reconstructed without
  stale PIDs, workers, or sockets.
- No test or composition path binds a Pigeon protocol endpoint or accepts a
  Semtech/LoRaWAN/management request as part of this slice.

## Remaining limitations

- The actor system uses a fixed per-actor ZeroMQ HWM as a transport safeguard,
  but the application-level bound is the atomic admission counter and its
  reserved control slot; HWM alone is not treated as the queue guarantee.
- Public names and exact policy choices (capacity values, reserved control
  capacity, overflow error, drain deadline, restart-hook signature, and
  whether the shell recreates an actor or only reports a restart request) are
  not prescribed by ADR-0004. Choose one small policy, expose/test it, and
  record it in the coding handoff. Do not implement a full supervisor or
  durable recovery system here.
- The current application already owns a ZeroMQ context and starts UDP/MQTT/
  HTTP listeners in `src/app/server.zig`; the coding role must preserve the
  no-Pigeon-traffic boundary and avoid coupling `src/lib` to app routes.
- Z0 records `TENANTS-001` as covered and `TENANTS-002` plus normalization and
  lookup/update rows as gaps. This slice can prove shell-level tenant
  identity/namespace isolation only; repository-level collision resolution is
  explicitly deferred to the typed tenant/repository slice.
- UI tests do not apply because no `ui/` path is in scope. No new guide,
  reference, architecture page, or ADR is required unless the implementation
  exposes a new reusable public contract; `dokku check --format json` remains
  mandatory.

## Slice sizing

This is one reviewable runtime boundary: copied tenant-aware envelopes,
bounded admission, actor failure/restart hooks, and deterministic shutdown are
one ownership state machine. Application composition is included only to make
resource ownership and no-traffic behavior observable. KV, outbox, and domain
tenant repositories are independent and already proposed as subsequent slices;
no further split is proposed.
