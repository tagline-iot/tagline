# Implementation slice: outbox-mqtt-integration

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

Integrate the transactional outbox relay with the existing MQTT application path, preserving destination validation, QoS acknowledgement ordering, retry identity, and end-to-end integration coverage.

## Requirement IDs

ADR-003 Protocol integration,post-ADR follow-up

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Protocol integration, post-ADR follow-up — connect the committed outbox relay to the application MQTT path without weakening protocol or delivery guarantees | [ADR-003 Decision](../../../adr/0003-transactional-outbox.md#decision) and [Storage model](../../../adr/0003-transactional-outbox.md#storage-model) require at-least-once delivery, stable `event_id`, claim/publish/conditional-ack ordering, short SQLite transactions, and publication outside the write transaction. The existing adapter contract in `src/app/outbox/transport.zig`/`mqtt.zig` additionally requires MQTT QoS 1 success only after matching PUBACK and permanent rejection for invalid destinations. The post-ADR objective supplies the application-integration requirement. | `src/app/server.zig` is the composition root and currently starts only the inbound MQTT listener; `src/app/outbox/relay.zig` owns worker lifecycle and relay ordering; `src/app/outbox/mqtt.zig` owns MQTT 3.1.1 wire encoding, topic validation, and PUBACK handling; `src/app/config.zig` is the configuration seam if a concrete outbound broker/factory needs runtime settings; `src/app.zig` owns the database lifetime that must outlive the relay. Keep `src/lib` protocol/business-free. | Add an application-level integration test using a deterministic local/scripted MQTT stream or loopback broker factory: enqueue/insert one committed event, start the composition/relay, observe CONNECT/CONNACK, QoS-1 PUBLISH with exact binary payload and stable identity mapping, matching PUBACK, then verify the same outbox row is marked delivered. Add destination-rejection, retry-after-connect/read/write failure, wrong-PUBACK, retry/recovery with unchanged `event_id` and payload, and shutdown/resource cleanup coverage. Preserve existing MQTT adapter and relay tests. | A focused host test demonstrates end-to-end `pending -> processing -> MQTT PUBACK -> delivered`, with no SQLite acknowledgement before PUBACK; invalid topics become dead/permanent without opening a stream; retryable failures leave the event claimable and a later attempt republishes the same event identity/payload; relay stop completes before `App.deinit`. |

## Scope

### Included

- Wire the existing application relay lifecycle to an MQTT transport at the
  composition boundary, keeping all SQLite work on the relay worker and all
  MQTT I/O outside claim/update transactions.
- Define the smallest concrete broker-stream/factory seam needed by the
  application path (including runtime configuration only if required), while
  preserving the injected factory used by deterministic tests.
- Exercise the complete durable path from a committed outbox row through MQTT
  CONNECT/CONNACK, QoS 1 PUBLISH, matching PUBACK, and fenced delivery update.
- Cover destination validation before connection, retryable connection and I/O
  failures, wrong or truncated acknowledgements, stable retry identity/payload,
  lease recovery, and relay shutdown ordering/resource cleanup.
- Update source-level API/configuration comments or the appropriate existing
  reference page if the chosen broker/factory becomes a reusable operator-facing
  setting. ADR-003 remains the decision source; do not rewrite it.

### Excluded

- Redesigning inbound MQTT parsing, subscriptions, authentication, retained or
  session state, or the placeholder business behavior in
  `src/app/mqtt/handler.zig`; this slice integrates outbound relay delivery.
- Changing the outbox schema, transaction/enqueue API, claim/fencing SQL,
  retry/backoff/retention/metrics policy, or MQTT wire semantics already
  established by the adapter slice except where an integration test exposes a
  correctness defect.
- External broker dependencies in the focused suite, nondeterministic network
  tests, TLS/authentication redesign, or a generic outbound networking layer.
- Changes to `src/lib` protocol/business policy, UI files, QuickJS, HTTP, or
  LoRaWAN paths.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox MQTT|MQTT relay|MQTT integration|outbox retry|outbox delivery'`, repeated to check deterministic lifecycle behavior | Must show the end-to-end pending/processing/PUBACK/delivered path, rejection and retry identity cases, and clean shutdown. |
| Full host verification | always | `make tagline-host-ci` | Must pass with the existing application, adapter, relay, and integration tests. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Must report zero errors/issues; run `dokku nav` only if a reusable reference/config page is added. |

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

- An invalid/empty/NUL-containing MQTT destination is rejected before opening
  a stream; the row follows the existing permanent/dead policy and is never
  falsely acknowledged.
- A connect, CONNACK, write, read, timeout, disconnect, malformed packet, or
  wrong PUBACK failure closes the stream and returns retryable status where
  appropriate. The relay leaves the row pending/retryable or dead according
  to its existing policy, never delivered before the matching PUBACK.
- A successful QoS 1 attempt sends the exact copied binary payload and stable
  event identity mapping, then only the current `event_id` + `lease_token`
  can mark the row delivered. The adapter must not mutate or retain the
  repository-owned event after the call.
- After a failed attempt or expired lease, a later attempt republishes the
  same `event_id` and payload; a fresh lease token is used for the conditional
  update, and stale acknowledgements cannot complete a newer lease.
- Empty payloads, fragmented reads/writes, repeated wakeups, empty queues,
  and relay stop while idle or publishing remain safe. Relay worker join,
  stream close, packet buffers, database statements, libuv handles, and temp
  database/WAL files are released on success and every injected failure path.
- Application startup failure while creating the broker stream/factory does
  not destroy the database prematurely; shutdown stops/joins the relay before
  `App.deinit` destroys its `Db`.

## Remaining limitations

- The current application has no outbound broker host/port or concrete stream
  connector: the MQTT publisher accepts an injected `Factory`, while
  `src/app/server.zig` owns only an inbound TCP listener. Coding must inspect
  the available networking seam and choose the smallest safe composition
  solution. If production integration requires a new broker endpoint or
  authentication contract not implied by the objective, stop and ask the
  owner rather than inventing deployment semantics.
- ADR-003 and the existing adapter tests do not prescribe how a durable event
  maps to MQTT topic versus event metadata, how the broker endpoint is
  configured, or whether relay startup is unconditional. The implementation
  must preserve the existing `event.destination` topic mapping and stable
  identity/payload, document any new config/defaults, and make startup and
  shutdown ownership explicit.
- The focused gate should use an injected/local deterministic broker seam; a
  real external broker, TLS, credentials, and inbound MQTT application
  semantics are not evidence for this slice.
- No separate guide or ADR is currently needed: ADR-003, the adapter source
  comments, and this plan remain authoritative unless coding introduces a
  reusable operator-facing configuration.

## Slice sizing

This is one reviewable slice. The composition-root lifecycle, MQTT publisher
factory seam, relay ordering, and end-to-end acknowledgement test form one
integration boundary; splitting lifecycle from the protocol test would leave
the key guarantee unverified. Keep production changes to the application
composition/configuration and existing outbox MQTT/relay modules, with focused
tests and only the documentation needed for any newly exposed configuration.
