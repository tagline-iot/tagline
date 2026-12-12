# Implementation slice: outbox-transport-adapters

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

Define the outbox publish transport contract and implement MQTT and HTTP adapters with mock transports, acknowledgement semantics, and focused tests.

## Requirement IDs

ADR-003 Transport interface,slice 4

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| ADR-003 Relay flow, slice 4 — transport contract and publish-result semantics | [ADR-003 Relay flow](../../../adr/0003-transactional-outbox.md#storage-model) requires committed events to be published outside the SQLite claim transaction, with stable `event_id` and conditional acknowledgement using `event_id` plus `lease_token`; [SLICES.md](../../SLICES.md) narrows this slice to mock, MQTT, and HTTP adapters. | New application transport modules under `src/app` should own the destination mapping and adapter policy; `src/app/repository/impl/outbox_repository.zig` remains the claim/ack persistence boundary. The contract should accept a claimed event without retaining borrowed memory and return an explicit acknowledged/retryable/permanent result. No transport code belongs in `src/lib` unless a narrowly reusable socket/client primitive is required. | Add contract-level mock tests for successful acknowledgement, retryable failure, permanent rejection, copied/borrowed event lifetime, and no SQLite work during publication. Add MQTT wire tests for connection/handshake, QoS-1 publish and PUBACK, malformed/rejected protocol responses, timeout/connection failure, destination validation, and cleanup. Add HTTP tests for exact request mapping, binary body/identity metadata, 2xx acknowledgement, retryable 408/429/5xx responses, permanent 3xx/4xx responses, malformed URL, timeout, and connection cleanup. Use a local deterministic test server or injected I/O seam; do not depend on an external broker/service. | Focused transport tests prove that an adapter returns acknowledged only after protocol-level success (MQTT PUBACK or HTTP 2xx), classifies failures without falsely acknowledging, preserves the event identity needed for later fenced repository acknowledgement, and releases sockets/buffers on success and failure. |

## Scope

### Included

- Define one synchronous, application-owned publish interface for a claimed
  outbox event and a result type that distinguishes protocol acknowledgement,
  retryable transport failure, and permanent destination/protocol rejection.
  The contract must state that the event is borrowed for the call only and
  that the adapter must not acknowledge the SQLite row itself.
- Implement a deterministic mock transport with configurable results and
  captured, independently owned event fields for relay and failure-path tests.
- Implement an MQTT publisher for the chosen supported wire version and QoS
  level. It must validate the destination, establish/connect as needed,
  publish the event payload, wait for the matching protocol acknowledgement,
  classify connection/protocol/rejection failures, and close/free all owned
  resources on every path.
- Implement an HTTP publisher that maps the destination to a validated URL,
  sends the binary payload and stable event metadata through a documented
  request shape, treats only the configured success status class as an
  acknowledgement, and classifies timeout, transport, redirect, client, and
  server failures for the later retry policy.
- Add focused unit/integration-style tests using injected or loopback
  endpoints, register the modules in `src/test_root.zig`, and document the
  selected wire mappings and result semantics in source-level API comments or
  the appropriate reference page if the contract is public beyond this slice.

### Excluded

- Claiming, lease recovery, conditional `event_id`/`lease_token` database
  acknowledgement, retry/backoff, dead-letter transitions, scheduling,
  retention, metrics, backpressure, or libuv wakeups. The caller in a later
  relay slice owns the sequence: publish outside SQLite, then acknowledge only
  with the claimed identity and lease token.
- MQTT broker discovery, subscriptions, inbound MQTT handling, TLS/config
  changes unrelated to the outbound adapter, authentication redesign, and
  production broker/service dependencies. Tests must remain local and
  deterministic.
- A generic outbound networking framework or changes to the existing inbound
  HTTP/MQTT listeners. Reuse existing primitives where suitable, but keep
  protocol/business mapping in `src/app`.
- The `kvstore/` package and UI paths; this slice targets the application
  outbox created by `src/app/migrations.zig` and `src/app/repository`.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox transport|MQTT publisher|HTTP publisher|mock transport'`; then `make tagline-host-ci` | Passed independently in testing pass 4; both exit 0. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed independently in testing pass 4: `errors=0`, `issues=[]`. |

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

- A claimed event is published only after its claim transaction has already
  committed; the adapter has no database handle and cannot mark delivery.
- Mock success returns acknowledgement and captures a deep copy; mutating or
  freeing the caller's event after the call cannot alter captured data.
- Mock retryable/permanent results pass through unchanged and never invoke a
  repository acknowledgement callback.
- MQTT waits for the broker's accepted connection response and the matching
  QoS acknowledgement. Partial writes/reads, malformed packets, wrong packet
  identifiers, broker refusal, timeout, and disconnect return a non-success
  result and close/free the connection and packet buffers.
- HTTP writes the complete request before interpreting the response; binary,
  empty, and large-within-limit payloads are preserved. 2xx is acknowledged;
  timeout/connection/408/429/5xx are retryable; malformed destination,
  unsupported scheme, and non-retryable 3xx/4xx are permanent, with the exact
  policy recorded by coding. The response status line must be validated as an
  HTTP status line before a 2xx result can acknowledge. A timeout must be
  representable by the adapter seam and covered as retryable. Response/body
  buffers and connections are released on every status and parse path.
- Reusing one adapter for sequential publishes does not leak state or reuse a
  prior acknowledgement; destroying an adapter while a request fails leaves
  no open test socket. No test requires a real broker or external HTTP host.

## Remaining limitations

- ADR-003 does not prescribe Zig names, MQTT version/QoS, URL-to-request
  mapping, authentication, timeout values, status classification, or how
  `event_id`, `event_type`, and `aggregate_id` appear on the wire. Coding must
  choose the smallest deterministic policy compatible with the existing
  binary payload and document it in the contract comments and handoff. The
  minimum invariant is that the stable event identity is available to the
  consumer and that an adapter does not report success before the protocol
  acknowledgement.
- The current repository exposes claimed events and fenced acknowledgement,
  but no relay loop. This slice should test adapter results and wire behavior
  directly; integration that marks a row delivered after a publish belongs to
  the later relay/operations slices.
- There is no existing outbound TCP/HTTP client abstraction. The coding role
  must verify the available Zig standard-library APIs and isolate any socket
  seam needed for deterministic tests; it must not change the inbound server
  contract to make tests convenient.
- The UI test gate does not apply because no `ui/` paths are in scope. Full
  host CI and the dokku documentation check remain required.

## Slice sizing

This is one reviewable slice. The interface, mock, MQTT acknowledgement path,
HTTP status mapping, and focused tests are one coupled contract: splitting an
adapter from the result semantics would leave the relay unable to interpret
success and failure consistently. Claims, retries, scheduling, and libuv
wakeups are already separate slices, so no further split is proposed.
